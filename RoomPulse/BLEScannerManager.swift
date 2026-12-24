import Foundation
import CoreBluetooth
import Combine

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
    }

    @Published private(set) var devices: [Device] = []
    @Published private(set) var bluetoothStateText: String = "Starting"
    @Published var enabled: Bool = true {
        didSet { enabled ? startScanIfPossible() : stopScan() }
    }
    /// Show only Apple devices (iPhone / AirPods / Watch / Find My) vs every BLE advertiser.
    @Published var appleOnly: Bool = true

    // Incoming friend ping events (RoomPulse beacon whose ping counter increased).
    @Published private(set) var lastFriendPingName: String = ""
    @Published private(set) var friendPingFlashTrigger: Int = 0
    @Published private(set) var friendCount: Int = 0

    /// Latest camera yaw supplied by the AR manager (main thread).
    var currentYaw: Float = 0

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
        if let mfg = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data, mfg.count >= 2 {
            let bytes = [UInt8](mfg)
            // Company ID is little-endian; Apple = 0x004C -> 4C 00.
            if bytes[0] == 0x4C && bytes[1] == 0x00 {
                isApple = true
                appleKind = Self.appleSubtype(bytes)
            }
        }
        let localName = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name
        let tx = (advertisementData[CBAdvertisementDataTxPowerLevelKey] as? NSNumber)?.floatValue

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
            if let seq = pingSeq {
                if let prev = d.pingSequence, seq != prev {
                    fireFriendPing(name: d.friendCallsign ?? "FRIEND")
                }
                d.pingSequence = seq
            }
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
            store[id] = d
        }
        publish()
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
            if appleOnly && !d.isApple && !d.isFriend { return nil }
            let dist = Self.estimateDistance(rssi: d.smoothedRSSI, txPower: d.txPower, exponent: pathLossExponent)
            var label: String
            if let n = d.name, !n.isEmpty {
                label = n
            } else {
                label = d.isApple ? d.appleKind : "BLE Device"
            }
            var kind: TargetKind = d.isApple ? .appleBLE : .ble
            if d.isFriend {
                kind = .friend
                label = (d.friendCallsign?.isEmpty == false) ? d.friendCallsign! : "FRIEND"
            }
            return SensorTarget(id: "ble-" + d.id.uuidString,
                                kind: kind,
                                label: label,
                                distance: dist,
                                worldYaw: d.peakYaw,
                                worldPosition: nil,
                                relativeDirection: nil,
                                rssi: d.smoothedRSSI,
                                lastSeen: d.lastSeen,
                                isApple: d.isApple)
        }
    }
}
