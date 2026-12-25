import Foundation
import AVFoundation
import Accelerate

/// Acoustic echolocation: plays a short 18-20 kHz chirp from the speaker and listens on the mic.
/// The direct speaker->mic path and the first wall reflection are found by matched filtering
/// (cross-correlation with the chirp), and the gap between them gives a rough front-wall distance.
final class AcousticSonarManager: ObservableObject {

    @Published private(set) var running = false
    @Published private(set) var wallDistance: Float? = nil
    /// Alias used by the fusion engine.
    var estimatedDistanceMeters: Float? { running ? wallDistance : nil }
    @Published private(set) var echoStrength: Float = 0
    @Published private(set) var waveform: [Float] = []
    @Published private(set) var peakIndex: Int? = nil
    @Published private(set) var statusText = "Off"

    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private var chirp: [Float] = []
    private var chirpBuffer: AVAudioPCMBuffer?

    private let lock = NSLock()
    private var ring: [Float] = []
    private var writeCount: Int = 0          // total samples written
    private var chirpMark: Int? = nil         // ring write count when chirp playback was scheduled
    private let ringSize = 48000 * 2

    private var sampleRate: Double = 48000
    private var timer: Timer?
    private var pendingAnalysis = false
    private let chirpDuration = 0.015
    private let speedOfSound: Float = 343

    /// Round 4 mod settings.
    var chirpGain: Float = 0.55 {
        didSet { player.volume = min(max(chirpGain, 0), 1) }
    }
    /// Higher = accepts weaker echoes (threshold = 2.5 / sensitivity).
    var sensitivity: Float = 1.0

    // Display window: 0 .. 60 ms after chirp start (~10 m round trip => 5 m wall)
    private let displaySeconds = 0.060

    init() {
        ring = [Float](repeating: 0, count: ringSize)
    }

    // MARK: - Control

    /// Round 4: user intent, so a pending mic-permission callback can't start sonar after it was switched off.
    private var wantsRunning = false

    func start() {
        wantsRunning = true
        guard !running else { return }
        requestMicPermission { [weak self] granted in
            DispatchQueue.main.async {
                guard let self = self, self.wantsRunning, !self.running else { return }
                guard granted else { self.statusText = "Mic permission denied"; return }
                self.startEngine()
            }
        }
    }

    private func requestMicPermission(_ completion: @escaping (Bool) -> Void) {
        AVAudioApplication.requestRecordPermission { granted in completion(granted) }
    }

    func stop() {
        wantsRunning = false
        timer?.invalidate()
        timer = nil
        if engine.isRunning {
            engine.inputNode.removeTap(onBus: 0)
            player.stop()
            engine.stop()
        }
        running = false
        statusText = "Off"
        wallDistance = nil
        waveform = []
    }

    private func startEngine() {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .measurement, options: [.defaultToSpeaker, .mixWithOthers])
            try session.setPreferredSampleRate(48000)
            try session.setActive(true)
        } catch {
            statusText = "Audio session error"
            return
        }

        let input = engine.inputNode
        let inFormat = input.outputFormat(forBus: 0)
        guard inFormat.sampleRate > 0, inFormat.channelCount > 0 else {
            statusText = "No mic input"
            return
        }
        sampleRate = inFormat.sampleRate

        // Playback format: mono float at the input sample rate.
        guard let playFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false) else {
            statusText = "Format error"
            return
        }
        if player.engine == nil { engine.attach(player) }
        engine.connect(player, to: engine.mainMixerNode, format: playFormat)
        engine.mainMixerNode.outputVolume = 1.0
        player.volume = min(max(chirpGain, 0), 1)

        makeChirp(format: playFormat)

        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 1024, format: inFormat) { [weak self] buffer, _ in
            self?.capture(buffer)
        }

        do {
            engine.prepare()
            try engine.start()
            player.play()
        } catch {
            statusText = "Engine failed to start"
            return
        }

        running = true
        statusText = "Chirping 18-20 kHz"
        timer = Timer.scheduledTimer(withTimeInterval: 0.6, repeats: true) { [weak self] _ in
            self?.fireChirp()
        }
        fireChirp()
    }

    private func makeChirp(format: AVAudioFormat) {
        let n = Int(sampleRate * chirpDuration)
        var c = [Float](repeating: 0, count: n)
        let f0 = 18000.0, f1 = 20000.0
        let k = (f1 - f0) / chirpDuration
        for i in 0..<n {
            let t = Double(i) / sampleRate
            let phase = 2 * Double.pi * (f0 * t + 0.5 * k * t * t)
            // Hann window to avoid clicks
            let w = 0.5 - 0.5 * cos(2 * Double.pi * Double(i) / Double(max(n - 1, 1)))
            c[i] = Float(sin(phase) * w) * 0.9
        }
        chirp = c
        guard let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n)),
              let ch = buf.floatChannelData else { return }
        buf.frameLength = AVAudioFrameCount(n)
        for i in 0..<n { ch[0][i] = c[i] }
        chirpBuffer = buf
    }

    private func fireChirp() {
        guard !AppAudio.muted else { return }
        guard running, let buf = chirpBuffer else { return }
        lock.lock()
        chirpMark = writeCount
        lock.unlock()
        player.scheduleBuffer(buf, completionHandler: nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            self?.analyze()
        }
    }

    private func capture(_ buffer: AVAudioPCMBuffer) {
        guard let data = buffer.floatChannelData else { return }
        let n = Int(buffer.frameLength)
        let ch = data[0]
        lock.lock()
        for i in 0..<n {
            ring[writeCount % ringSize] = ch[i]
            writeCount += 1
        }
        lock.unlock()
    }

    // MARK: - Echo detection

    private func analyze() {
        guard running else { return }
        let windowLen = Int(sampleRate * displaySeconds) + chirp.count
        lock.lock()
        guard let mark = chirpMark, writeCount - mark >= windowLen, writeCount - mark < ringSize else {
            lock.unlock()
            return
        }
        // Start slightly before the mark to absorb scheduling latency.
        let pre = Int(sampleRate * 0.005)
        let start = mark - pre
        var sig = [Float](repeating: 0, count: windowLen + pre)
        for i in 0..<sig.count {
            let idx = start + i
            sig[i] = idx >= 0 ? ring[idx % ringSize] : 0
        }
        lock.unlock()

        // High-pass-ish: remove DC
        var mean: Float = 0
        vDSP_meanv(sig, 1, &mean, vDSP_Length(sig.count))
        var negMean = -mean
        vDSP_vsadd(sig, 1, &negMean, &sig, 1, vDSP_Length(sig.count))

        // Matched filter: cross-correlation with chirp
        let lags = sig.count - chirp.count
        guard lags > 10 else { return }
        var corr = [Float](repeating: 0, count: lags)
        chirp.withUnsafeBufferPointer { cp in
            sig.withUnsafeBufferPointer { sp in
                for lag in 0..<lags {
                    var dot: Float = 0
                    vDSP_dotpr(sp.baseAddress! + lag, 1, cp.baseAddress!, 1, &dot, vDSP_Length(chirp.count))
                    corr[lag] = abs(dot)
                }
            }
        }
        // Smooth envelope a little
        var env = corr
        if lags > 4 {
            for i in 2..<(lags - 2) {
                env[i] = (corr[i-2] + corr[i-1] + corr[i] + corr[i+1] + corr[i+2]) / 5
            }
        }

        // Direct path = strongest peak in the first ~12 ms after start
        let directSearchEnd = min(lags - 1, pre + Int(sampleRate * 0.012))
        var directIdx = 0
        var directVal: Float = 0
        for i in 0...directSearchEnd where env[i] > directVal {
            directVal = env[i]; directIdx = i
        }

        // Echo search: after direct peak + chirp compression gap, up to end of window.
        // Minimum separation ~1.5 ms (~0.26 m).
        let minSep = Int(sampleRate * 0.0015)
        let searchStart = min(directIdx + minSep, lags - 1)
        var echoIdx: Int? = nil
        var echoVal: Float = 0
        var noiseFloor: Float = 0
        if searchStart < lags - 2 {
            for i in searchStart..<(lags - 1) { noiseFloor += env[i] }
            noiseFloor /= Float(lags - 1 - searchStart)
            for i in (searchStart + 1)..<(lags - 1) {
                if env[i] > env[i - 1] && env[i] >= env[i + 1] && env[i] > echoVal {
                    // local maxima
                    echoVal = env[i]
                    echoIdx = i
                }
            }
        }

        var distance: Float? = nil
        var strength: Float = 0
        if let e = echoIdx, directVal > 0, echoVal > noiseFloor * (2.5 / min(max(sensitivity, 0.2), 2.5)) {
            let dt = Float(e - directIdx) / Float(sampleRate)
            let d = dt * speedOfSound / 2
            if d >= 0.15 && d <= 6 {
                distance = d
                strength = min(echoVal / directVal, 1)
            }
        }

        // Downsample envelope for the mini oscilloscope (96 bars)
        let bars = 96
        var wave = [Float](repeating: 0, count: bars)
        let maxV = max(env.max() ?? 1, 1e-9)
        for b in 0..<bars {
            let s = b * lags / bars
            let e = max(s + 1, (b + 1) * lags / bars)
            var m: Float = 0
            for i in s..<min(e, lags) { m = max(m, env[i]) }
            wave[b] = m / maxV
        }
        var peakBar: Int? = nil
        if let e = echoIdx, distance != nil { peakBar = e * bars / lags }

        DispatchQueue.main.async {
            if let d = distance {
                if let old = self.wallDistance { self.wallDistance = old * 0.6 + d * 0.4 } else { self.wallDistance = d }
            } else {
                self.wallDistance = nil
            }
            self.echoStrength = strength
            self.waveform = wave
            self.peakIndex = peakBar
            self.statusText = distance == nil ? "No clear echo" : "Echo locked"
        }
    }
}
