import Foundation
import simd

enum TargetKind: String {
    case uwb = "UWB LOCK"
    case appleBLE = "APPLE DEVICE"
    case ble = "BLE DEVICE"
    case friend = "RP FRIEND"
}

extension TargetKind {
    /// Higher = more important when sorting fused targets.
    var priority: Int {
        switch self {
        case .uwb: return 3
        case .friend: return 2
        case .appleBLE: return 1
        case .ble: return 0
        }
    }
}

/// A unified radar / AR target produced by the BLE scanner or the UWB tracker.
struct SensorTarget: Identifiable, Equatable {
    let id: String
    var kind: TargetKind
    var label: String
    /// Smoothed distance estimate in meters.
    var distance: Float
    /// World-space yaw (radians) of the estimated direction, if known.
    var worldYaw: Float?
    /// Exact AR world position when UWB + camera assistance provides one.
    var worldPosition: SIMD3<Float>?
    /// Direction relative to the phone in camera space (x right, y up, -z forward), if known.
    var relativeDirection: SIMD3<Float>?
    var rssi: Float?
    var lastSeen: Date
    var isApple: Bool
    var isPhoneDevice: Bool = false
    var isMapped: Bool = false
    var category: DeviceCategory = .routerOther
    var bleID: UUID? = nil
    var rssiDelta: Float = 0
    var rssiJitter: Float = 0
    var isTriggered: Bool = false
    var triggerLevel: Float = 0
    var isTripwireAnchor: Bool = false

    var isUWB: Bool { kind == .uwb }
}

enum SensorMath {
    /// Horizontal heading of the camera's forward (-Z) axis in ARKit world space.
    /// 0 = world -Z, positive = turning to the right.
    static func cameraYaw(_ t: simd_float4x4) -> Float {
        let f = SIMD3<Float>(-t.columns.2.x, 0, -t.columns.2.z)
        if simd_length(f) < 1e-4 { return 0 }
        return atan2(f.x, -f.z)
    }

    static func cameraPosition(_ t: simd_float4x4) -> SIMD3<Float> {
        SIMD3<Float>(t.columns.3.x, t.columns.3.y, t.columns.3.z)
    }

    /// Camera look direction in ARKit world space (-Z).
    static func cameraForward(_ t: simd_float4x4) -> SIMD3<Float> {
        let f = SIMD3<Float>(-t.columns.2.x, -t.columns.2.y, -t.columns.2.z)
        let len = simd_length(f)
        if len < 1e-4 { return SIMD3<Float>(0, 0, -1) }
        return f / len
    }

    /// Wrap angle to (-pi, pi].
    static func wrapAngle(_ a: Float) -> Float {
        guard a.isFinite else { return 0 }
        var x = a
        while x > .pi { x -= 2 * .pi }
        while x <= -.pi { x += 2 * .pi }
        return x
    }

    /// Horizontal unit vector for a world yaw.
    static func direction(forYaw yaw: Float) -> SIMD3<Float> {
        SIMD3<Float>(sin(yaw), 0, -cos(yaw))
    }

    /// Bearing of a world point relative to the camera heading (0 = straight ahead, + = right).
    static func relativeBearing(to point: SIMD3<Float>, camera: simd_float4x4) -> Float {
        let d = point - cameraPosition(camera)
        let yaw = atan2(d.x, -d.z)
        return wrapAngle(yaw - cameraYaw(camera))
    }

    static func formatMeters(_ m: Float?) -> String {
        guard let m = m, m.isFinite else { return "--.-m" }
        return String(format: "%.2fm", m)
    }
}
