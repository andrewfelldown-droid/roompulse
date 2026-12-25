import Foundation
import AVFoundation

/// Lightweight procedural sonar / Geiger tick. No audio assets.
final class BLEProximityPingSound {
    static let shared = BLEProximityPingSound()
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private var ready = false
    private let sampleRate: Double = 44100

    private func setup() {
        guard !ready else { return }
        guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1) else { return }
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        do {
            try engine.start()
            player.play()
            ready = true
        } catch {
            ready = false
        }
    }

    func stop() {
        player.stop()
        if engine.isRunning { engine.pause() }
    }

    /// Plays a short tick whose pitch rises with proximity (0 = far, 1 = close) and aim lock.
    func ping(proximity: Float, aimed: Bool) {
        guard !AppAudio.muted else { return }
        setup()
        guard ready else { return }
        if !engine.isRunning { try? engine.start(); player.play() }
        let p = min(max(proximity, 0), 1)
        let pitch = 780.0 + Double(p) * 980.0 + (aimed ? 220.0 : 0)
        guard let buffer = makeTick(frequency: pitch) else { return }
        player.scheduleBuffer(buffer, completionHandler: nil)
    }

    private func makeTick(frequency: Double) -> AVAudioPCMBuffer? {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1) else { return nil }
        let n = Int(sampleRate * 0.045)
        guard n > 1,
              let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n)),
              let ch = buf.floatChannelData else { return nil }
        buf.frameLength = AVAudioFrameCount(n)
        for i in 0..<n {
            let t = Double(i) / sampleRate
            let env = exp(-t * 62)
            let tone = sin(2 * Double.pi * frequency * t)
            let click = sin(2 * Double.pi * (frequency * 2.15) * t) * 0.28
            ch[0][i] = Float((tone + click) * env) * 0.42
        }
        return buf
    }
}
