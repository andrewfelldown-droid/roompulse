import Foundation
import Combine
import simd
import UIKit
import AVFoundation
import AudioToolbox

/// Build 8 Phone Finder: pick a target phone, fuse UWB (when the lost phone also
/// runs RoomPulse) with a BLE RSSI probability grid, and expose a world-space
/// estimate whose uncertainty drives the pixel fog.
final class PhoneFinderManager: ObservableObject {

    enum Target: Equatable {
        case uwb(String)
        case ble(UUID)
    }

    struct Estimate {
        var worldPosition: SIMD3<Float>
        var uncertaintyMeters: Float
        var distanceMeters: Float
        var label: String
        var source: String
        var uwbLocked: Bool
    }

    @Published private(set) var selected: Target? = nil
    @Published private(set) var estimate: Estimate? = nil
    @Published private(set) var statusText: String = "Pick a phone"
    @Published private(set) var sampleCount: Int = 0
    @Published private(set) var beFoundFlashID: Int = 0
    @Published var beFoundVisible: Bool = false

    private var bleSamples: [BLEMapSample] = []
    private var lastSampleCamera: SIMD3<Float>? = nil
    private var lastSampleAt: Date = .distantPast
    private var lastGridAt: Date = .distantPast
    private let chirp = PhoneFinderChirpSound()
    private var torchWork: DispatchWorkItem?

    func select(_ target: Target?) {
        selected = target
        bleSamples.removeAll()
        lastSampleCamera = nil
        lastSampleAt = .distantPast
        lastGridAt = .distantPast
        sampleCount = 0
        if target == nil {
            estimate = nil
            statusText = "Pick a phone"
        }
    }

    func clear() {
        select(nil)
    }

    /// Called from the HUD tick (~15 Hz). Walk samples tighten the BLE grid.
    func tick(ble: BLEScannerManager,
              uwb: UWBTrackerManager,
              roomPoints: [SIMD3<Float>],
              camera: simd_float4x4,
              pathLossExponent: Float) {
        let origin = SensorMath.cameraPosition(camera)
        guard origin.x.isFinite, origin.y.isFinite, origin.z.isFinite else { return }

        switch selected {
        case .uwb(let id):
            applyUWB(id: id, uwb: uwb, camera: camera)
        case .ble(let id):
            applyBLE(id: id, ble: ble, roomPoints: roomPoints, camera: camera,
                     origin: origin, pathLossExponent: pathLossExponent)
        case .none:
            estimate = nil
            statusText = uwb.connectedPeers.isEmpty ? "Pick a phone" : "RoomPulse peer nearby"
        }
    }

    func ping(uwb: UWBTrackerManager) {
        uwb.sendFinderPing()
        statusText = uwb.connectedPeers.isEmpty ? "Ping sent · waiting for peer" : "Ping sent"
    }

    /// Lost phone: chirp + screen/torch flash when the finder taps Ping.
    func handleIncomingFinderPing() {
        chirp.play()
        flashTorch()
        AudioServicesPlaySystemSound(kSystemSoundID_Vibrate)
        UINotificationFeedbackGenerator().notificationOccurred(.warning)
        beFoundFlashID += 1
        beFoundVisible = true
        let id = beFoundFlashID
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.4) { [weak self] in
            guard let self = self, self.beFoundFlashID == id else { return }
            self.beFoundVisible = false
        }
    }

    // MARK: - UWB

    private func applyUWB(id: String, uwb: UWBTrackerManager, camera: simd_float4x4) {
        guard let lock = uwb.locks.first(where: { $0.id == id }) ?? uwb.locks.first else {
            estimate = nil
            statusText = "Waiting for UWB lock"
            return
        }
        let origin = SensorMath.cameraPosition(camera)
        var world = lock.worldPosition
        if world == nil, let d = lock.distance, d.isFinite {
            if let dir = lock.direction, simd_length(dir) > 1e-4 {
                let local = simd_normalize(dir) * d
                let w = camera * SIMD4<Float>(local.x, local.y, local.z, 1)
                world = SIMD3<Float>(w.x, w.y, w.z)
            } else {
                let yaw = SensorMath.cameraYaw(camera)
                world = origin + SensorMath.direction(forYaw: yaw) * d
            }
        }
        guard let world, world.x.isFinite, world.y.isFinite, world.z.isFinite else {
            estimate = nil
            statusText = "UWB ranging · sweep the phone"
            return
        }
        let dist = lock.distance ?? simd_distance(world, origin)
        let uncertainty: Float
        if lock.worldPosition != nil {
            uncertainty = 0.16
        } else if lock.direction != nil {
            uncertainty = 0.42
        } else {
            uncertainty = 1.15
        }
        estimate = Estimate(worldPosition: world,
                            uncertaintyMeters: uncertainty,
                            distanceMeters: dist.isFinite ? dist : simd_distance(world, origin),
                            label: lock.peerName,
                            source: lock.worldPosition != nil ? "UWB LOCK" : "UWB RANGE",
                            uwbLocked: lock.worldPosition != nil)
        statusText = estimate?.uwbLocked == true ? "UWB lock · pixel fog tight" : "UWB ranging"
    }

    // MARK: - BLE probability grid

    private func applyBLE(id: UUID,
                          ble: BLEScannerManager,
                          roomPoints: [SIMD3<Float>],
                          camera: simd_float4x4,
                          origin: SIMD3<Float>,
                          pathLossExponent: Float) {
        guard let device = ble.devices.first(where: { $0.id == id }) else {
            estimate = nil
            statusText = "Target phone not in BLE range"
            return
        }

        recordFinderSample(device: device, origin: origin, camera: camera, pathLossExponent: pathLossExponent)
        sampleCount = bleSamples.count

        let now = Date()
        let shouldSolve = now.timeIntervalSince(lastGridAt) >= 0.28 || estimate == nil
        if shouldSolve {
            lastGridAt = now
            if let solved = solveProbabilityGrid(device: device,
                                                 roomPoints: roomPoints,
                                                 origin: origin,
                                                 pathLossExponent: pathLossExponent,
                                                 ble: ble) {
                estimate = solved
            }
        } else if var current = estimate {
            current.distanceMeters = simd_distance(current.worldPosition, origin)
            estimate = current
        }

        if let estimate {
            statusText = String(format: "BLE grid · %d samples · ±%.2fm", sampleCount, estimate.uncertaintyMeters)
        } else {
            statusText = "Walk the room · collecting RSSI"
        }
    }

    private func recordFinderSample(device: BLEScannerManager.Device,
                                    origin: SIMD3<Float>,
                                    camera: simd_float4x4,
                                    pathLossExponent: Float) {
        let rssi = device.smoothedRSSI
        guard rssi.isFinite, rssi < 0, rssi > -110 else { return }
        let moved: Float
        if let last = lastSampleCamera {
            moved = simd_distance(last, origin)
        } else {
            moved = 99
        }
        let elapsed = Date().timeIntervalSince(lastSampleAt)
        guard moved >= 0.12 || elapsed >= 0.45 || bleSamples.isEmpty else { return }

        let dist = BLEScannerManager.estimateDistance(rssi: rssi, txPower: device.txPower, exponent: pathLossExponent)
        bleSamples.append(BLEMapSample(cameraWorldPosition: origin,
                                       rssi: Double(rssi),
                                       estimatedDistance: dist,
                                       cameraYaw: SensorMath.cameraYaw(camera)))
        if bleSamples.count > 64 {
            bleSamples.removeFirst(bleSamples.count - 64)
        }
        lastSampleCamera = origin
        lastSampleAt = Date()

        // Seed with the scanner's walk samples so the grid starts from mapped poses.
        if bleSamples.count < 6 {
            for sample in device.samples where sample.cameraWorldPosition.x.isFinite {
                if bleSamples.contains(where: { simd_distance($0.cameraWorldPosition, sample.cameraWorldPosition) < 0.08 }) {
                    continue
                }
                bleSamples.append(sample)
            }
        }
    }

    /// Discrete posterior over voxels covering the scanned room. Each RSSI sample
    /// is tagged with the ARKit camera pose; walking adds independent viewpoints
    /// and the high-probability mass shrinks toward the phone.
    private func solveProbabilityGrid(device: BLEScannerManager.Device,
                                      roomPoints: [SIMD3<Float>],
                                      origin: SIMD3<Float>,
                                      pathLossExponent: Float,
                                      ble: BLEScannerManager) -> Estimate? {
        var samples = bleSamples
        if samples.count < 2 {
            samples.append(contentsOf: device.samples)
        }
        guard !samples.isEmpty else {
            return fallbackEstimate(device: device, origin: origin, pathLossExponent: pathLossExponent, ble: ble)
        }

        let bounds = roomBounds(points: roomPoints, samples: samples, origin: origin)
        var cell: Float = 0.28
        var nx = 1, ny = 1, nz = 1
        func rebuildDims() {
            nx = max(2, Int(ceil((bounds.max.x - bounds.min.x) / cell)))
            ny = max(2, Int(ceil((bounds.max.y - bounds.min.y) / cell)))
            nz = max(2, Int(ceil((bounds.max.z - bounds.min.z) / cell)))
        }
        rebuildDims()
        while nx * ny * nz > 3200 && cell < 0.70 {
            cell += 0.06
            rebuildDims()
        }

        let n = min(max(pathLossExponent, 1.6), 4.0)
        let ref = device.txPower ?? -59
        let sigma: Float = 6.2
        var logs: [Float] = []
        logs.reserveCapacity(nx * ny * nz)
        var positions: [SIMD3<Float>] = []
        positions.reserveCapacity(nx * ny * nz)

        var ix = 0
        while ix < nx {
            var iy = 0
            while iy < ny {
                var iz = 0
                while iz < nz {
                    let p = SIMD3<Float>(
                        bounds.min.x + (Float(ix) + 0.5) * cell,
                        bounds.min.y + (Float(iy) + 0.5) * cell,
                        bounds.min.z + (Float(iz) + 0.5) * cell
                    )
                    var logP: Float = 0
                    for s in samples {
                        let d = max(simd_distance(p, s.cameraWorldPosition), 0.25)
                        let expected = ref - 10 * n * log10(d)
                        let err = Float(s.rssi) - expected
                        logP += -0.5 * (err * err) / (sigma * sigma)
                    }
                    logs.append(logP)
                    positions.append(p)
                    iz += 1
                }
                iy += 1
            }
            ix += 1
        }

        guard let maxLog = logs.max(), maxLog.isFinite else {
            return fallbackEstimate(device: device, origin: origin, pathLossExponent: pathLossExponent, ble: ble)
        }

        var weightSum: Float = 0
        var centroid = SIMD3<Float>(repeating: 0)
        var weights: [Float] = []
        weights.reserveCapacity(logs.count)
        for i in 0..<logs.count {
            let w = exp(logs[i] - maxLog)
            weights.append(w)
            weightSum += w
            centroid += positions[i] * w
        }
        guard weightSum > 1e-6 else {
            return fallbackEstimate(device: device, origin: origin, pathLossExponent: pathLossExponent, ble: ble)
        }
        centroid /= weightSum
        guard centroid.x.isFinite, centroid.y.isFinite, centroid.z.isFinite else { return nil }

        var varSum: Float = 0
        var mass: Float = 0
        let keep = weightSum * 0.08
        for i in 0..<weights.count where weights[i] >= keep / Float(max(weights.count, 1)) || weights[i] > 0.12 {
            let d2 = simd_length_squared(positions[i] - centroid)
            varSum += weights[i] * d2
            mass += weights[i]
        }
        var uncertainty = mass > 0 ? sqrt(varSum / mass) : 2.4
        // Walking (more spatially spread samples) tightens the posterior.
        let spread = sampleSpread(samples)
        let tighten = min(max(spread / 2.4, 0.35), 1)
        uncertainty = min(max(uncertainty / tighten, 0.32), 3.6)
        if device.positionLocked, let locked = device.lockedWorldPosition {
            centroid = centroid * 0.35 + locked * 0.65
            uncertainty = min(uncertainty, 0.55)
        }

        let dist = simd_distance(centroid, origin)
        return Estimate(worldPosition: centroid,
                        uncertaintyMeters: uncertainty,
                        distanceMeters: dist,
                        label: ble.displayName(for: device),
                        source: "BLE GRID",
                        uwbLocked: false)
    }

    private func fallbackEstimate(device: BLEScannerManager.Device,
                                  origin: SIMD3<Float>,
                                  pathLossExponent: Float,
                                  ble: BLEScannerManager) -> Estimate? {
        guard let world = ble.estimatedWorldPosition(for: device) else { return nil }
        let dist = simd_distance(world, origin)
        return Estimate(worldPosition: world,
                        uncertaintyMeters: 2.2,
                        distanceMeters: dist,
                        label: ble.displayName(for: device),
                        source: "BLE RSSI",
                        uwbLocked: false)
    }

    private func roomBounds(points: [SIMD3<Float>],
                            samples: [BLEMapSample],
                            origin: SIMD3<Float>) -> (min: SIMD3<Float>, max: SIMD3<Float>) {
        var mn = origin - SIMD3<Float>(3.2, 1.4, 3.2)
        var mx = origin + SIMD3<Float>(3.2, 1.6, 3.2)
        for p in points where p.x.isFinite && p.y.isFinite && p.z.isFinite {
            mn = simd_min(mn, p)
            mx = simd_max(mx, p)
        }
        for s in samples {
            mn = simd_min(mn, s.cameraWorldPosition - SIMD3<Float>(repeating: 1.2))
            mx = simd_max(mx, s.cameraWorldPosition + SIMD3<Float>(repeating: 1.2))
        }
        mn -= SIMD3<Float>(0.35, 0.25, 0.35)
        mx += SIMD3<Float>(0.35, 0.35, 0.35)
        // Keep a usable indoor volume even before the mesh fills in.
        if mx.x - mn.x < 2.0 { mn.x -= 1; mx.x += 1 }
        if mx.z - mn.z < 2.0 { mn.z -= 1; mx.z += 1 }
        if mx.y - mn.y < 1.2 { mn.y -= 0.4; mx.y += 0.6 }
        return (mn, mx)
    }

    private func sampleSpread(_ samples: [BLEMapSample]) -> Float {
        var best: Float = 0
        for i in 0..<samples.count {
            for j in (i + 1)..<samples.count {
                best = max(best, simd_distance(samples[i].cameraWorldPosition, samples[j].cameraWorldPosition))
            }
        }
        return best
    }

    private func flashTorch() {
        torchWork?.cancel()
        guard let device = AVCaptureDevice.default(for: .video), device.hasTorch else { return }
        do {
            try device.lockForConfiguration()
            if device.isTorchModeSupported(.on) {
                try device.setTorchModeOn(level: 1.0)
            }
            device.unlockForConfiguration()
        } catch {
            return
        }
        let work = DispatchWorkItem {
            guard let device = AVCaptureDevice.default(for: .video), device.hasTorch else { return }
            do {
                try device.lockForConfiguration()
                device.torchMode = .off
                device.unlockForConfiguration()
            } catch {}
        }
        torchWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6, execute: work)
    }
}

/// Loud finder chirp. Plays even when the HUD is muted so a couch-lost phone can be heard.
final class PhoneFinderChirpSound {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private var buffer: AVAudioPCMBuffer?
    private var ready = false

    private func setup() {
        guard !ready else { return }
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1) else { return }
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        let sr = 44100.0
        let n = Int(sr * 0.85)
        guard let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n)),
              let ch = buf.floatChannelData else { return }
        buf.frameLength = AVAudioFrameCount(n)
        for i in 0..<n {
            let t = Double(i) / sr
            let burst = t.truncatingRemainder(dividingBy: 0.28)
            let env = exp(-burst * 9)
            let freq = 1480.0 + 620.0 * sin(2 * Double.pi * 7.5 * t)
            ch[0][i] = Float(sin(2 * Double.pi * freq * t) * env) * 0.72
        }
        buffer = buf
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, options: [.mixWithOthers, .duckOthers])
            try AVAudioSession.sharedInstance().setActive(true)
            try engine.start()
            player.play()
            ready = true
        } catch {
            ready = false
        }
    }

    func play() {
        setup()
        guard ready, let buffer = buffer else { return }
        if !engine.isRunning { try? engine.start(); player.play() }
        player.scheduleBuffer(buffer, completionHandler: nil)
    }
}
