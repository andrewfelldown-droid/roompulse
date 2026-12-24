import Foundation
import RealityKit
import Combine
import simd

/// Round 3: 3D RF Heatmap.
/// While `enabled`, samples the BLE environment (passive devices + RoomPulse friend beacons)
/// as the user walks and asks ARLiDARManager to drop a translucent glowing cloud ~0.6 m in
/// front of the camera, gated so a new cloud only appears after ~0.35 m of movement.
final class RFHeatmapManager: ObservableObject {

    @Published var enabled: Bool = false {
        didSet {
            // Re-arm so the first cloud appears right away when the map is switched on.
            if enabled && !oldValue { lastSampleCameraPosition = nil }
        }
    }
    /// Smoothed live RF intensity, 0...1.
    @Published private(set) var intensity: Float = 0
    @Published private(set) var intensityPercent: Int = 0
    @Published private(set) var strongestRSSI: Float? = nil
    @Published private(set) var sourceCount: Int = 0
    @Published private(set) var friendSourceCount: Int = 0
    @Published private(set) var nodeCount: Int = 0
    @Published private(set) var bandText: String = "No RF"

    let forwardOffset: Float = 0.6
    let minSpacing: Float = 0.35
    /// Round 4 mod setting: minimum movement between clouds (meters).
    var spacingMeters: Float = 0.35
    /// Minimum time between samples (guards against tracking jumps placing bursts).
    let minInterval: TimeInterval = 0.25

    private weak var ar: ARLiDARManager?
    private var lastSampleCameraPosition: SIMD3<Float>? = nil
    private var lastSampleTime = Date.distantPast

    func attach(ar: ARLiDARManager) {
        self.ar = ar
    }

    // MARK: - Intensity

    /// Normalized RF intensity from live BLE devices / RoomPulse friend beacons.
    /// Combines the strongest smoothed RSSI (mapped -100...-40 dBm -> 0...1)
    /// with device density (0...8 devices -> 0...1), weighted 65/35, plus a small
    /// boost when a RoomPulse friend beacon is present. Clamped to 0...1.
    func updateIntensity(devices: [BLEScannerManager.Device], scanning: Bool) {
        let live = scanning ? devices : []
        sourceCount = live.count
        friendSourceCount = live.filter { $0.isFriend }.count

        var raw: Float = 0
        if let strongest = live.map({ $0.smoothedRSSI }).max() {
            strongestRSSI = strongest
            let rssiNorm = min(max((strongest + 100) / 60, 0), 1)
            let densityNorm = min(Float(live.count) / 8, 1)
            raw = 0.65 * rssiNorm + 0.35 * densityNorm
            if friendSourceCount > 0 { raw += 0.08 }
        } else {
            strongestRSSI = nil
        }
        raw = min(max(raw, 0), 1)

        // Light temporal smoothing so cloud colors don't flicker between samples.
        let smoothed = intensity * 0.6 + raw * 0.4
        let clamped = min(max(smoothed, 0), 1)
        if abs(clamped - intensity) > 0.002 { intensity = clamped }
        let pct = Int((intensity * 100).rounded())
        if pct != intensityPercent { intensityPercent = pct }

        let band: String
        if live.isEmpty {
            band = "No RF"
        } else if intensity < 0.33 {
            band = "Weak"
        } else if intensity <= 0.66 {
            band = "Medium"
        } else {
            band = "Strong"
        }
        if band != bandText { bandText = band }
    }

    // MARK: - Sampling

    /// Called on the main thread from the HUD refresh (~15 Hz).
    func tick(cameraTransform: simd_float4x4, trackingNormal: Bool) {
        guard let ar = ar else { return }
        if nodeCount != ar.rfCloudCount { nodeCount = ar.rfCloudCount }
        guard enabled, trackingNormal else { return }

        let camPos = SensorMath.cameraPosition(cameraTransform)
        guard camPos.x.isFinite, camPos.y.isFinite, camPos.z.isFinite else { return }
        if let last = lastSampleCameraPosition, simd_distance(camPos, last) < max(spacingMeters, 0.05) { return }
        guard Date().timeIntervalSince(lastSampleTime) >= minInterval else { return }

        var forward = SIMD3<Float>(-cameraTransform.columns.2.x,
                                   -cameraTransform.columns.2.y,
                                   -cameraTransform.columns.2.z)
        let len = simd_length(forward)
        guard len > 1e-4 else { return }
        forward /= len

        let cloudPosition = camPos + forward * forwardOffset
        ar.placeRFCloud(at: cloudPosition, intensity: intensity)
        lastSampleCameraPosition = camPos
        lastSampleTime = Date()
        nodeCount = ar.rfCloudCount
    }

    /// Clears all RF clouds and re-arms sampling.
    func clearClouds() {
        ar?.clearRFClouds()
        lastSampleCameraPosition = nil
        nodeCount = 0
    }
}
