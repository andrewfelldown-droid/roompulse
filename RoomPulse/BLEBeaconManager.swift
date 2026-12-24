import Foundation
import CoreBluetooth
import Combine

/// Broadcasts RoomPulse's own BLE beacon so other iPhones running RoomPulse can spot this phone
/// (and its PING counter) with their passive scanner.
/// Advertised local name format: "RP:<CALLSIGN>:<SEQ>" e.g. "RP:DREW:0".
final class BLEBeaconManager: NSObject, ObservableObject, CBPeripheralManagerDelegate {

    static let serviceUUID = CBUUID(string: "7A4E91B0-4F12-4C8A-9E31-5D82A4F0B1C3")
    static let namePrefix = "RP:"
    static let callsignKey = "roompulse.callsign"

    @Published private(set) var broadcasting = false
    @Published private(set) var statusText = "Off"
    @Published private(set) var pingSequence: Int = 0
    @Published var txEnabled: Bool = true {
        didSet { txEnabled ? start() : stop() }
    }
    @Published var callsign: String = BLEBeaconManager.loadCallsign() {
        didSet {
            let clean = Self.sanitize(callsign)
            if clean != callsign { callsign = clean; return }
            UserDefaults.standard.set(callsign, forKey: Self.callsignKey)
            if broadcasting { restartAdvertising() }
        }
    }

    private var peripheral: CBPeripheralManager?
    /// Round 4 mod setting: total advertising restarts per PING (1...6).
    var pingBurstCount: Int = 3
    private var serviceAdded = false
    private var wantAdvertising = false

    static func loadCallsign() -> String {
        let saved = UserDefaults.standard.string(forKey: callsignKey) ?? "DREW"
        let clean = sanitize(saved)
        return clean.isEmpty ? "DREW" : clean
    }

    /// Letters/digits only, uppercase, max 8 chars (keeps the advertisement small).
    static func sanitize(_ s: String) -> String {
        let filtered = s.uppercased().filter { $0.isLetter || $0.isNumber }
        return String(filtered.prefix(8))
    }

    var advertisedName: String {
        "\(Self.namePrefix)\(callsign.isEmpty ? "DREW" : callsign):\(pingSequence)"
    }

    func start() {
        wantAdvertising = true
        if peripheral == nil {
            peripheral = CBPeripheralManager(delegate: self, queue: .main,
                                             options: [CBPeripheralManagerOptionShowPowerAlertKey: false])
        } else if peripheral?.state == .poweredOn {
            beginAdvertising()
        }
    }

    func stop() {
        wantAdvertising = false
        peripheral?.stopAdvertising()
        broadcasting = false
        statusText = "Off"
    }

    /// Increment the ping counter and restart advertising in a short burst so nearby scanners
    /// immediately pick up the new name.
    func ping() {
        pingSequence = (pingSequence + 1) % 1000
        guard txEnabled else { return }
        if !wantAdvertising { start() }
        restartAdvertising()
        // Burst: restart (pingBurstCount - 1) more times, 0.35 s apart.
        let extra = min(max(pingBurstCount, 1), 6) - 1
        let delays: [Double] = (0..<extra).map { 0.35 * Double($0 + 1) }
        for delay in delays {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self = self, self.wantAdvertising else { return }
                self.restartAdvertising()
            }
        }
    }

    private func beginAdvertising() {
        guard wantAdvertising, let p = peripheral, p.state == .poweredOn else { return }
        if !serviceAdded {
            let service = CBMutableService(type: Self.serviceUUID, primary: true)
            p.add(service)
            serviceAdded = true
        }
        if p.isAdvertising { p.stopAdvertising() }
        p.startAdvertising([
            CBAdvertisementDataServiceUUIDsKey: [Self.serviceUUID],
            CBAdvertisementDataLocalNameKey: advertisedName
        ])
    }

    private func restartAdvertising() {
        guard let p = peripheral, p.state == .poweredOn else { return }
        p.stopAdvertising()
        beginAdvertising()
    }

    // MARK: - CBPeripheralManagerDelegate

    func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        switch peripheral.state {
        case .poweredOn:
            statusText = "Ready"
            if wantAdvertising { beginAdvertising() }
        case .poweredOff: statusText = "Bluetooth Off"; broadcasting = false
        case .unauthorized: statusText = "Not Authorized"; broadcasting = false
        case .unsupported: statusText = "Unsupported"; broadcasting = false
        case .resetting: statusText = "Resetting"
        case .unknown: statusText = "Unknown"
        @unknown default: statusText = "Unknown"
        }
    }

    func peripheralManagerDidStartAdvertising(_ peripheral: CBPeripheralManager, error: Error?) {
        if let error = error {
            broadcasting = false
            statusText = "TX error: \(error.localizedDescription)"
        } else {
            broadcasting = true
            statusText = "Broadcasting \(advertisedName)"
        }
    }
}
