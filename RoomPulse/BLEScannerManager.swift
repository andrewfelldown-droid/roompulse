import Foundation
import CoreBluetooth
import Combine
import simd

struct BLEMapSample {
    var cameraWorldPosition: SIMD3<Float>
    var rssi: Double
    var estimatedDistance: Float
}

enum DeviceCategory: String, CaseIterable, Identifiable {
    case phone
    case laptop
    case tvSpeaker
    case routerOther

    var id: String { rawValue }

    var badge: String {
        switch self {
        case .phone: return "PHONE"
        case .laptop: return "LAPTOP"
        case .tvSpeaker: return "TV/AUDIO"
        case .routerOther: return "ROUTER/BLE"
        }
    }

    var toggleTitle: String {
        switch self {
        case .phone: return "Phones"
        case .laptop: return "Laptops"
        case .tvSpeaker: return "TVs/Audio"
        case .routerOther: return "Routers/Other"
        }
    }
}

/// Passive BLE scanner: listens to every advertising Bluetooth device nearby (unpaired),
/// smooths RSSI, estimates distance, and tracks the camera heading where each device was loudest
/// so it can be given an estimated world direction.
final class BLEScannerManager: NSObject, ObservableObject, CBCentralManagerDelegate {

    struct Device: Identifiable {
        let id: UUID
        var name: String?
        var isApple: Bool
        var appleKind: String
        var smoothedRSSI: Float
        var peakRSSI: Float
        var peakYaw: Float?
        var txPower: Float?
        var lastSeen: Date
        var firstSeen: Date
        var isFriend: Bool = false
        var friendCallsign: String? = nil
        var pingSequence: Int? = nil
        var worldPosition: SIMD3<Float>? = nil
        var peakCameraPosition: SIMD3<Float>? = nil
        var peakForward: SIMD3<Float>? = nil
        var manufacturerFallback: String = "BLE Device"
        var isPhoneDevice: Bool = false
        var isMapped: Bool = false
        var mappedWorldPosition: SIMD3<Float>? = nil
        var samples: [BLEMapSample] = []
        var appleContinuityType: UInt8? = nil
        var isFastPair: Bool = false
        var manufacturerID: UInt16? = nil
        var category: DeviceCategory = .routerOther
    }

    @Published private(set) var devices: [Device] = []
    @Published private(set) var bluetoothStateText: String = "Starting"
    @Published var enabled: Bool = true {
        didSet { enabled ? startScanIfPossible() : stopScan() }
    }
    /// Cycle All / Apple / RoomPulse. Default All so nearby BLE devices appear immediately.
    @Published var filterMode: BLEFilterMode = .all

    // Incoming friend ping events (RoomPulse beacon whose ping counter increased).
    @Published private(set) var lastFriendPingName: String = ""
    @Published private(set) var friendPingFlashTrigger: Int = 0
    @Published private(set) var friendCount: Int = 0

    /// Latest camera yaw supplied by the AR manager (main thread).
    var currentYaw: Float = 0
    /// Latest AR camera transform, used to place and refine BLE world positions.
    var cameraTransform: simd_float4x4 = matrix_identity_float4x4

    /// Round 4 mod settings: weight of each new RSSI sample (0.05...0.90) and path-loss exponent (1.6...4.0).
    var smoothingAlpha: Float = 0.25
    var pathLossExponent: Float = 2.4

    private var central: CBCentralManager?
    private var store: [UUID: Device] = [:]
    private var pruneTimer: Timer?
    private let staleAfter: TimeInterval = 12
    static let roomPulseService = CBUUID(string: "7A4E91B0-4F12-4C8A-9E31-5D82A4F0B1C3")

    override init() {
        super.init()
    }

    func start() {
        if central == nil {
            central = CBCentralManager(delegate: self, queue: .main,
                                       options: [CBCentralManagerOptionShowPowerAlertKey: true])
        }
        if pruneTimer == nil {
            pruneTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
                self?.prune()
            }
        }
    }

    func stop() {
        stopScan()
        pruneTimer?.invalidate()
        pruneTimer = nil
    }

    // MARK: - Scanning

    private func startScanIfPossible() {
        guard enabled, let central = central, central.state == .poweredOn else { return }
        if !central.isScanning {
            central.scanForPeripherals(withServices: nil,
                                       options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
        }
        bluetoothStateText = "Scanning"
    }

    private func stopScan() {
        central?.stopScan()
        if bluetoothStateText == "Scanning" { bluetoothStateText = "Paused" }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            bluetoothStateText = "On"
            startScanIfPossible()
        case .poweredOff: bluetoothStateText = "Bluetooth Off"
        case .unauthorized: bluetoothStateText = "Not Authorized"
        case .unsupported: bluetoothStateText = "Unsupported"
        case .resetting: bluetoothStateText = "Resetting"
        case .unknown: bluetoothStateText = "Unknown"
        @unknown default: bluetoothStateText = "Unknown"
        }
    }

    func centralManager(_ central: CBCentralManager,
                        didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any],
                        rssi RSSI: NSNumber) {
        let rssi = RSSI.floatValue
        // 127 means RSSI unavailable.
        guard rssi < 0, rssi > -110 else { return }

        let id = peripheral.identifier
        let now = Date()
        var isApple = false
        var appleKind = "BLE Device"
        var manufacturerID: UInt16? = nil
        if let mfg = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data, mfg.count >= 2 {
            let bytes = [UInt8](mfg)
            manufacturerID = UInt16(bytes[0]) | (UInt16(bytes[1]) << 8)
            // Company ID is little-endian; Apple = 0x004C -> 4C 00.
            if bytes[0] == 0x4C && bytes[1] == 0x00 {
                isApple = true
                appleKind = Self.appleSubtype(bytes)
            }
        }
        let localName = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name
        let tx = (advertisementData[CBAdvertisementDataTxPowerLevelKey] as? NSNumber)?.floatValue
        let manufacturerFallback = Self.manufacturerLabel(advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data, isApple: isApple, appleKind: appleKind)
        let isFastPair = Self.advertisementHasFastPair(advertisementData)

        // RoomPulse Friend Beacon detection: service UUID or "RP:" local-name prefix.
        var isFriend = false
        var friendCallsign: String? = nil
        var pingSeq: Int? = nil
        let serviceLists: [[CBUUID]] = [
            (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID]) ?? [],
            (advertisementData[CBAdvertisementDataOverflowServiceUUIDsKey] as? [CBUUID]) ?? []
        ]
        if serviceLists.contains(where: { $0.contains(Self.roomPulseService) }) { isFriend = true }
        if let ln = advertisementData[CBAdvertisementDataLocalNameKey] as? String, ln.hasPrefix("RP:") {
            isFriend = true
            let parts = ln.split(separator: ":", omittingEmptySubsequences: false)
            if parts.count >= 2 { friendCallsign = String(parts[1]) }
            if parts.count >= 3 { pingSeq = Int(parts[2]) }
        }

        if var d = store[id] {
            let a = min(max(smoothingAlpha, 0.01), 1.0)
            d.smoothedRSSI = d.smoothedRSSI * (1 - a) + rssi * a
            if let localName = localName, !localName.isEmpty { d.name = localName }
            if isApple { d.isApple = true; d.appleKind = appleKind }
            if let tx = tx { d.txPower = tx }
            if let appleType = Self.appleContinuityType(advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data) {
                d.appleContinuityType = appleType
            }
            if isFastPair { d.isFastPair = true }
            if let manufacturerID { d.manufacturerID = manufacturerID }
            d.lastSeen = now
            // Track the heading where this device is loudest (peak hold with slow decay so it can adapt).
            let decayedPeak = d.peakRSSI - 0.15
            if d.smoothedRSSI >= decayedPeak || d.peakYaw == nil {
                d.peakRSSI = max(d.smoothedRSSI, decayedPeak)
                d.peakYaw = currentYaw
            } else {
                d.peakRSSI = decayedPeak
            }
            if isFriend { d.isFriend = true }
            if let fc = friendCallsign, !fc.isEmpty { d.friendCallsign = fc }
            if d.manufacturerFallback == "BLE Device" { d.manufacturerFallback = manufacturerFallback }
            Self.applyCategory(&d)
            if let seq = pingSeq {
                if let prev = d.pingSequence, seq != prev {
                    fireFriendPing(name: d.friendCallsign ?? "FRIEND")
                }
                d.pingSequence = seq
            }
            recordMappingSample(&d, rssi: d.smoothedRSSI)
            store[id] = d
        } else {
            var d = Device(id: id,
                           name: localName,
                           isApple: isApple,
                           appleKind: appleKind,
                           smoothedRSSI: rssi,
                           peakRSSI: rssi,
                           peakYaw: currentYaw,
                           txPower: tx,
                           lastSeen: now,
                           firstSeen: now)
            d.isFriend = isFriend
            d.friendCallsign = friendCallsign
            d.pingSequence = pingSeq
            d.manufacturerFallback = manufacturerFallback
            d.appleContinuityType = Self.appleContinuityType(advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data)
            d.isFastPair = isFastPair
            d.manufacturerID = manufacturerID
            Self.applyCategory(&d)
            recordMappingSample(&d, rssi: rssi)
            store[id] = d
        }
        publish()
    }

    /// Records a walk sample only after the camera has moved far enough, then
    /// trilaterates once the path has enough baseline. Never drops an unmapped
    /// device in front of the camera on the first advertisement.
    private func recordMappingSample(_ device: inout Device, rssi: Float) {
        let origin = SensorMath.cameraPosition(cameraTransform)
        guard origin.x.isFinite, origin.y.isFinite, origin.z.isFinite else { return }
        let dist = Self.estimateDistance(rssi: rssi, txPower: device.txPower, exponent: pathLossExponent)
        if device.peakCameraPosition == nil || rssi >= device.peakRSSI - 0.4 {
            device.peakCameraPosition = origin
            device.peakForward = SensorMath.cameraForward(cameraTransform)
            device.peakYaw = currentYaw
        }
        if let last = device.samples.last, simd_distance(last.cameraWorldPosition, origin) < 0.35 {
            tryMap(&device)
            return
        }
        device.samples.append(BLEMapSample(cameraWorldPosition: origin, rssi: Double(rssi), estimatedDistance: dist))
        if device.samples.count > 28 {
            device.samples.removeFirst(device.samples.count - 28)
        }
        tryMap(&device)
    }

    private func tryMap(_ device: inout Device) {
        let positions = device.samples.map { $0.cameraWorldPosition }
        guard positions.count >= 3 || Self.baselineSpread(positions) >= 1.0 else { return }
        guard let peakCam = device.peakCameraPosition ?? positions.last else { return }
        let peakSample = device.samples.max(by: { $0.rssi < $1.rssi })
        let dist = peakSample?.estimatedDistance ?? 1.5
        let forward = device.peakForward ?? SIMD3<Float>(0, 0, -1)
        let seed = peakCam + forward * dist
        if let mapped = Self.trilaterate(samples: device.samples, seed: seed) {
            device.mappedWorldPosition = mapped
            device.worldPosition = mapped
            device.isMapped = true
        }
    }

    /// Called from the HUD tick so walking continues to collect samples between packets.
    func refineWorldPositions() {
        for (id, device) in store {
            var updated = device
            recordMappingSample(&updated, rssi: updated.smoothedRSSI)
            store[id] = updated
        }
        publish()
    }

    private static func baselineSpread(_ positions: [SIMD3<Float>]) -> Float {
        var best: Float = 0
        for i in 0..<positions.count {
            for j in (i + 1)..<positions.count {
                best = max(best, simd_distance(positions[i], positions[j]))
            }
        }
        return best
    }

    /// Weighted grid search around the strongest-RSSI camera pose using ||p - cam_i|| ≈ dist_i.
    private static func trilaterate(samples: [BLEMapSample], seed: SIMD3<Float>) -> SIMD3<Float>? {
        guard samples.count >= 2 else { return nil }
        var best = seed
        var bestCost = Float.greatestFiniteMagnitude
        let passes: [(radius: Float, step: Float)] = [(2.6, 0.28), (0.45, 0.09)]
        for pass in passes {
            let origin = best
            var x = origin.x - pass.radius
            while x <= origin.x + pass.radius {
                var y = origin.y - pass.radius
                while y <= origin.y + pass.radius {
                    var z = origin.z - pass.radius
                    while z <= origin.z + pass.radius {
                        let p = SIMD3<Float>(x, y, z)
                        var cost: Float = 0
                        for s in samples {
                            let err = simd_distance(p, s.cameraWorldPosition) - s.estimatedDistance
                            let weight = Float(max(0.2, (s.rssi + 100.0) / 55.0))
                            cost += weight * err * err
                        }
                        if cost < bestCost {
                            bestCost = cost
                            best = p
                        }
                        z += pass.step
                    }
                    y += pass.step
                }
                x += pass.step
            }
        }
        return bestCost.isFinite ? best : nil
    }

    static func applyCategory(_ device: inout Device) {
        device.category = classify(
            name: device.name,
            isFriend: device.isFriend,
            isApple: device.isApple,
            isFastPair: device.isFastPair,
            manufacturerID: device.manufacturerID,
            appleContinuityType: device.appleContinuityType
        )
        device.isPhoneDevice = device.category == .phone || device.isFriend
    }

    static func classify(name: String?,
                         isFriend: Bool,
                         isApple: Bool,
                         isFastPair: Bool,
                         manufacturerID: UInt16?,
                         appleContinuityType: UInt8?) -> DeviceCategory {
        if isFriend { return .phone }
        let lowered = (name ?? "").lowercased()

        let laptopHints = ["macbook", "imac", "mac mini", "mac studio", "ipad", "laptop", "desktop", "surface", "thinkpad", "victus", "pc"]
        let tvHints = ["apple tv", "fire tv", "tv", "uhd", "oled", "roku", "chromecast", "bose", "sonos", "soundlink", "soundbar", "speaker", "homepod", "airpod", "buds", "headphones", "jbl", "beats", "sony"]
        let routerHints = ["eero", "orbi", "unifi", "netgear", "asus", "linksys", "tp-link", "tplink", "starlink", "router", "gateway"]
        let phoneHints = ["iphone", "phone", "pixel", "galaxy", "android", "oneplus"]
        let applePhoneExclusions = ["watch", "airpods", "airpod", "macbook", "ipad", "homepod", "airtag", "tv"]
        let samsungPhoneExclusions = ["tv", "watch", "buds", "refrigerator", "soundbar"]
        let googlePhoneExclusions = ["nest", "home", "chromecast"]

        if containsAny(lowered, tvHints) { return .tvSpeaker }
        if containsAny(lowered, laptopHints) { return .laptop }
        if containsAny(lowered, routerHints) { return .routerOther }

        if isFastPair { return .phone }
        if (isApple || appleContinuityType != nil) && !containsAny(lowered, applePhoneExclusions) { return .phone }
        if manufacturerID == 0x0075 && !containsAny(lowered, samsungPhoneExclusions) { return .phone }
        if manufacturerID == 0x00E0 && !containsAny(lowered, googlePhoneExclusions) { return .phone }
        if containsAny(lowered, phoneHints) { return .phone }
        if manufacturerID == 0x0006 { return .laptop }
        return .routerOther
    }

    private static func containsAny(_ text: String, _ hints: [String]) -> Bool {
        hints.contains(where: { text.contains($0) })
    }

    static func isPhoneDevice(name: String?,
                              isFriend: Bool,
                              isApple: Bool,
                              isFastPair: Bool,
                              appleContinuityType: UInt8?) -> Bool {
        classify(name: name, isFriend: isFriend, isApple: isApple, isFastPair: isFastPair, manufacturerID: isApple ? 0x004C : nil, appleContinuityType: appleContinuityType) == .phone || isFriend
    }

    /// Android Fast Pair advertises service UUID 0xFE2C.
    private static func advertisementHasFastPair(_ advertisementData: [String: Any]) -> Bool {
        let fastPair = CBUUID(string: "FE2C")
        let lists: [[CBUUID]] = [
            (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID]) ?? [],
            (advertisementData[CBAdvertisementDataOverflowServiceUUIDsKey] as? [CBUUID]) ?? []
        ]
        return lists.contains(where: { $0.contains(fastPair) })
    }

    private static func appleContinuityType(_ data: Data?) -> UInt8? {
        guard let data = data, data.count >= 3 else { return nil }
        let bytes = [UInt8](data)
        guard bytes[0] == 0x4C, bytes[1] == 0x00 else { return nil }
        return bytes[2]
    }

    func displayName(for device: Device) -> String {
        if device.isFriend {
            if let callsign = device.friendCallsign, !callsign.isEmpty { return callsign }
            return "FRIEND"
        }
        if let name = device.name, !name.isEmpty { return name }
        if device.isApple { return device.appleKind }
        return device.manufacturerFallback
    }

    /// Best-effort label from Apple Continuity packet type (first byte after company ID).
    private static func appleSubtype(_ bytes: [UInt8]) -> String {
        guard bytes.count >= 3 else { return "Apple Device" }
        switch bytes[2] {
        case 0x02: return "Apple iBeacon"
        case 0x05: return "AirDrop (Apple)"
        case 0x07: return "AirPods / Apple Audio"
        case 0x09: return "Apple Setup"
        case 0x0C: return "Apple Handoff"
        case 0x0D: return "Apple Wi-Fi Settings"
        case 0x0E: return "Apple Hotspot"
        case 0x0F: return "Apple Nearby Action"
        case 0x10: return "Apple Nearby Info"
        case 0x12: return "Find My (Apple)"
        default: return "Apple Device"
        }
    }

    private static func manufacturerLabel(_ data: Data?, isApple: Bool, appleKind: String) -> String {
        if isApple { return appleKind }
        guard let data = data, data.count >= 2 else { return "BLE Device" }
        let bytes = [UInt8](data)
        let company = UInt16(bytes[0]) | (UInt16(bytes[1]) << 8)
        switch company {
        case 0x0006: return "Microsoft"
        case 0x000F: return "Broadcom"
        case 0x0075: return "Samsung"
        case 0x00E0: return "Google"
        case 0x0087: return "Garmin"
        case 0x0157: return "Huawei"
        case 0x038F: return "Xiaomi"
        default: return String(format: "BLE %04X", company)
        }
    }

    private func fireFriendPing(name: String) {
        lastFriendPingName = name
        friendPingFlashTrigger += 1
    }

    private func prune() {
        let cutoff = Date().addingTimeInterval(-staleAfter)
        let before = store.count
        store = store.filter { $0.value.lastSeen > cutoff }
        if store.count != before { publish() }
    }

    private func publish() {
        devices = store.values.sorted {
            if $0.isFriend != $1.isFriend { return $0.isFriend }
            return $0.smoothedRSSI > $1.smoothedRSSI
        }
        friendCount = store.values.filter { $0.isFriend }.count
    }

    // MARK: - Distance model

    /// Log-distance path loss model, clamped to a sane range.
    static func estimateDistance(rssi: Float, txPower: Float?, exponent: Float = 2.4) -> Float {
        // txPower here is the calibrated RSSI at 1 m when the advertiser broadcasts it; otherwise assume -59 dBm.
        let ref = txPower ?? -59
        let n: Float = min(max(exponent, 1.0), 6.0)
        let d = pow(10, (ref - rssi) / (10 * n))
        return min(max(d, 0.2), 30)
    }

    // MARK: - Targets

    func targets() -> [SensorTarget] {
        guard enabled else { return [] }
        return devices.compactMap { d in
            switch filterMode {
            case .all:
                break
            case .apple:
                if !d.isApple && !d.isFriend { return nil }
            case .roomPulse:
                if !d.isFriend { return nil }
            }
            let dist = Self.estimateDistance(rssi: d.smoothedRSSI, txPower: d.txPower, exponent: pathLossExponent)
            var kind: TargetKind = d.isApple ? .appleBLE : .ble
            if d.isFriend { kind = .friend }
            return SensorTarget(id: "ble-" + d.id.uuidString,
                                kind: kind,
                                label: displayName(for: d),
                                distance: dist,
                                worldYaw: d.peakYaw,
                                worldPosition: d.isMapped ? d.mappedWorldPosition : nil,
                                relativeDirection: nil,
                                rssi: d.smoothedRSSI,
                                lastSeen: d.lastSeen,
                                isApple: d.isApple,
                                isPhoneDevice: d.isPhoneDevice,
                                isMapped: d.isMapped,
                                category: d.category,
                                bleID: d.id)
        }
    }

    func visibleDevices() -> [Device] {
        devices.filter { d in
            switch filterMode {
            case .all: return true
            case .apple: return d.isApple || d.isFriend
            case .roomPulse: return d.isFriend
            }
        }
        .sorted { $0.smoothedRSSI > $1.smoothedRSSI }
    }
}
