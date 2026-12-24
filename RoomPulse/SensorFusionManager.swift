import Foundation
import Combine
import simd

struct FusedTarget: Identifiable, Equatable {
    let id: String
    var kind: TargetKind
    var label: String
    var distance: Float
    /// 0...100
    var confidencePercent: Int
    /// e.g. "UWB", "UWB+BLE", "RP-BEACON", "BLE-APPLE", "BLE"
    var sourceTag: String
}

/// Combines LiDAR, acoustic sonar, magnetometer/barometer, BLE and UWB into
/// fused range + fused target list with confidence scores.
final class SensorFusionManager: ObservableObject {

    @Published private(set) var fusedRangeMeters: Float? = nil
    @Published private(set) var rangeConfidencePercent: Int = 0
    @Published private(set) var rangeSources: [String] = []
    @Published private(set) var rangeNote: String = "No range"
    @Published private(set) var rangeDiverged = false

    @Published private(set) var fusedTargets: [FusedTarget] = []

    @Published private(set) var activeSensors: [String] = []

    // Round 3: RF heatmap cross-reference.
    @Published private(set) var rfIntensityPercent: Int = 0
    @Published private(set) var rfCloudCount: Int = 0
    @Published private(set) var rfNote: String = "RF map off"

    let agreementTolerance: Float = 0.35
    /// Round 4 mod settings: LiDAR share of the blend (0 = pure sonar, 1 = pure LiDAR) and agreement window (m).
    var lidarWeight: Float = 0.8
    var agreementWindowM: Float = 0.35

    /// - Parameters:
    ///   - lidarRange: center-screen LiDAR hit distance
    ///   - sonarRange: acoustic echo distance (nil when sonar off / no echo)
    func update(lidarRange: Float?,
                sonarRange: Float?,
                uwbTargets: [SensorTarget],
                bleTargets: [SensorTarget],
                bleTransmitting: Bool,
                magnetometerActive: Bool,
                barometerActive: Bool,
                uwbActive: Bool,
                bleScanning: Bool,
                rfMapActive: Bool = false,
                rfIntensityPercent: Int = 0,
                rfCloudCount: Int = 0) {
        fuseRange(lidar: lidarRange, sonar: sonarRange)
        fuseTargets(uwb: uwbTargets, ble: bleTargets)
        updateRF(active: rfMapActive, percent: rfIntensityPercent, clouds: rfCloudCount,
                 uwbTargets: uwbTargets, bleTargets: bleTargets)

        var chips: [String] = []
        if lidarRange != nil { chips.append("LiDAR") }
        if uwbActive { chips.append("UWB") }
        if bleScanning { chips.append("BLE") }
        if bleTransmitting { chips.append("BLE-TX") }
        if magnetometerActive { chips.append("MAG") }
        if barometerActive { chips.append("BARO") }
        if sonarRange != nil { chips.append("SONAR") }
        if rfMapActive { chips.append("RF-MAP") }
        if chips != activeSensors { activeSensors = chips }
    }

    private func fuseRange(lidar: Float?, sonar: Float?) {
        var range: Float? = nil
        var conf = 0
        var sources: [String] = []
        var note = "No range"
        var diverged = false

        switch (lidar, sonar) {
        case let (l?, s?):
            let diff = abs(l - s)
            // LiDAR weighted higher (hardware depth).
            let wL: Float = min(max(lidarWeight, 0), 1)
            let wS: Float = 1 - wL
            range = l * wL + s * wS
            sources = ["LiDAR", "SONAR"]
            let tol = max(agreementWindowM, 0.01)
            if diff <= tol {
                let agreement = 1 - diff / tol
                conf = Int(88 + 11 * agreement)
                note = "LiDAR+SONAR agree"
            } else {
                diverged = true
                conf = Int(max(55, 80 - diff * 10))
                note = String(format: "Diverging Δ%.2fm", diff)
            }
        case let (l?, nil):
            range = l
            sources = ["LiDAR"]
            conf = 85
            note = "LiDAR only"
        case let (nil, s?):
            range = s
            sources = ["SONAR"]
            conf = 45
            note = "SONAR only (approx)"
        case (nil, nil):
            break
        }

        fusedRangeMeters = range
        rangeConfidencePercent = min(max(conf, 0), 99)
        rangeSources = sources
        rangeNote = note
        rangeDiverged = diverged
    }

    /// Cross-references the live RF intensity with the fused target picture:
    /// reports how many BLE / friend / UWB sources back the current RF reading.
    private func updateRF(active: Bool, percent: Int, clouds: Int,
                          uwbTargets: [SensorTarget], bleTargets: [SensorTarget]) {
        let p = min(max(percent, 0), 100)
        if p != rfIntensityPercent { rfIntensityPercent = p }
        if clouds != rfCloudCount { rfCloudCount = clouds }
        let friends = bleTargets.filter { $0.kind == .friend }.count
        let bleCount = bleTargets.count - friends
        let note: String
        if !active {
            note = "RF map off"
        } else {
            var parts: [String] = []
            if bleCount > 0 { parts.append("\(bleCount) BLE") }
            if friends > 0 { parts.append("\(friends) RP") }
            if !uwbTargets.isEmpty { parts.append("\(uwbTargets.count) UWB") }
            note = parts.isEmpty ? "RF: no sources" : "RF src " + parts.joined(separator: " + ")
        }
        if note != rfNote { rfNote = note }
    }

    private func fuseTargets(uwb: [SensorTarget], ble: [SensorTarget]) {
        var out: [FusedTarget] = []
        let friends = ble.filter { $0.kind == .friend }

        for u in uwb {
            // A UWB-locked phone that also broadcasts a RoomPulse beacon: tag UWB+BLE.
            let alsoBeacon = !friends.isEmpty
            out.append(FusedTarget(id: u.id,
                                   kind: .uwb,
                                   label: u.label,
                                   distance: u.distance,
                                   confidencePercent: alsoBeacon ? 98 : 95,
                                   sourceTag: alsoBeacon ? "UWB+BLE" : "UWB"))
        }
        for b in ble {
            let rssi = b.rssi ?? -90
            // Map RSSI -40..-100 dBm to confidence.
            let base = Int(min(max((rssi + 100) / 60 * 60 + 15, 10), 75))
            switch b.kind {
            case .friend:
                out.append(FusedTarget(id: b.id, kind: .friend, label: b.label, distance: b.distance,
                                       confidencePercent: min(base + 10, 85), sourceTag: "RP-BEACON"))
            case .appleBLE:
                out.append(FusedTarget(id: b.id, kind: .appleBLE, label: b.label, distance: b.distance,
                                       confidencePercent: base, sourceTag: "BLE-APPLE"))
            default:
                out.append(FusedTarget(id: b.id, kind: .ble, label: b.label, distance: b.distance,
                                       confidencePercent: max(base - 10, 5), sourceTag: "BLE"))
            }
        }
        out.sort {
            if $0.kind.priority != $1.kind.priority { return $0.kind.priority > $1.kind.priority }
            return $0.distance < $1.distance
        }
        if out != fusedTargets { fusedTargets = out }
    }
}
