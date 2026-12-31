import Foundation
import CoreBluetooth
import Combine
import simd

struct BLEMapSample {
    var cameraWorldPosition: SIMD3<Float>
    var rssi: Double
    var estimatedDistance: Float
    var cameraYaw: Float = 0
}

struct BLERSSISample {
    var time: Date
    var rssi: Float
}

enum DeviceCategory: String, CaseIterable, Identifiable {
    case phone
    case laptop
    case tvAudio
    case routerOther

    var id: String { rawValue }

    var badge: String {
        switch self {
        case .phone: return "PHONE"
        case .laptop: return "LAPTOP"
        case .tvAudio: return "TV/AUDIO"
        case .routerOther: return "ROUTER/BLE"
        }
    }

    var toggleTitle: String {
        switch self {
        case .phone: return "Phones"
        case .laptop: return "Laptops"
        case .tvAudio: return "TVs/Audio"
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
        var manufacturerBytes: [UInt8] = []
        var mfgHex: String = ""
        var serviceUUIDs: [String] = []
        var phoneScore: Int = 0
        var phoneTriggers: [String] = []
        var packetCount: Int = 0
        var rssiWindow: [Float] = []
        var isConnectable: Bool = false
        var appearance: UInt16? = nil
        var categoryOverride: DeviceCategory? = nil
        /// Last valid raw RSSI (never 127 / unavailable).
        var currentRSSI: Float = 0
        /// Rolling 2.5 s ambient baseline used for live delta.
        var baselineRSSI: Float = 0
        /// currentRSSI - baselineRSSI.
        var rssiDelta: Float = 0
        /// Standard deviation of the rolling RSSI window (dBm).
        var rssiJitter: Float = 0
        var timedRSSI: [BLERSSISample] = []
        /// 1 = fully lit red trigger, decays toward 0 after hold.
        var triggerLevel: Float = 0
        var triggerHoldUntil: Date = .distantPast
        var isTriggered: Bool = false
        var isTripwireAnchor: Bool = false
        var lastTriggerAt: Date = .distantPast
        var baselineReady: Bool = false
        /// 0...1 triangulation confidence. 3D boxes spawn only at high confidence.
        var positionConfidence: Float = 0
        /// True once a static world position has been locked in.
        var positionLocked: Bool = false
        var lockedWorldPosition: SIMD3<Float>? = nil
        var mapResidual: Float = .greatestFiniteMagnitude
        /// Stationary ambient gadget muted from the phone-finder view (still a Tripwire anchor).
        var isStationaryMuted: Bool = false
        var payloadFingerprint: String = ""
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

    /// Live peak |delta| sparkline (dBm), newest last.
    @Published private(set) var deltaPulse: [Float] = []
    @Published private(set) var livePeakDelta: Float = 0
    @Published private(set) var packetRate: Int = 0
    @Published private(set) var triggerEventCount: Int = 0
    @Published private(set) var lastTriggerLabel: String = ""
    @Published private(set) var lastTriggerDelta: Float = 0
    @Published private(set) var activeTriggerCount: Int = 0
    @Published private(set) var tripwireAnchorCount: Int = 0
    @Published private(set) var stationaryMutedCount: Int = 0
    @Published private(set) var tapNearLockArmed: Bool = false
    @Published private(set) var tapNearLockProgress: Float = 0
    @Published private(set) var tapNearLockStatus: String = ""
    @Published private(set) var lastTripwireDipLabel: String = ""
    @Published private(set) var lastTripwireDipDelta: Float = 0
    @Published private(set) var tripwireDipCount: Int = 0

    /// Latest camera yaw supplied by the AR manager (main thread).
    var currentYaw: Float = 0
    /// Latest AR camera transform, used to place and refine BLE world positions.
    var cameraTransform: simd_float4x4 = matrix_identity_float4x4

    /// Round 4 mod settings: weight of each new RSSI sample (0.05...0.90) and path-loss exponent (1.6...4.0).
    var smoothingAlpha: Float = 0.25
    var pathLossExponent: Float = 2.4
    /// Live trigger threshold in dBm (2...10). Default ~4.8 matches a 4.5–5 dBm spike/dip.
    var triggerThresholdDBm: Float = 4.8
    var tripwireEnabled: Bool = false
    /// Optional lock so the pulse line can follow one device.
    var focusedDeviceID: UUID? = nil

    private var central: CBCentralManager?
    private var store: [UUID: Device] = [:]
    private var pruneTimer: Timer?
    private let staleAfter: TimeInterval = 12
    private var categoryOverrides: [UUID: DeviceCategory] = [:]
    private let overrideDefaultsKey = "roompulse.bleCategoryOverride"
    private var lastPublishAt = Date.distantPast
    private var publishScheduled = false
    private let publishInterval: TimeInterval = 0.12
    var rssiNoiseFloor: Float = -85
    static let roomPulseService = CBUUID(string: "7A4E91B0-4F12-4C8A-9E31-5D82A4F0B1C3")
    static let baselineWindow: TimeInterval = 3.0
    static let baselineWarmup: TimeInterval = 1.0
    static let triggerHold: TimeInterval = 1.15
    static let triggerDecay: TimeInterval = 0.75
    static let stationaryMuteWindow: TimeInterval = 3.0
    static let tapNearRSSI: Float = -50
    static let tapNearHold: TimeInterval = 2.0
    static let highConfidenceThreshold: Float = 0.78
    static let highConfidenceResidual: Float = 0.55
    private var tapNearCandidateID: UUID? = nil
    private var tapNearStartedAt: Date? = nil
    private var lockedFingerprint: String? = nil
    private var lastLockedRSSIForRematch: Float = -120
    private let pulseLimit = 48
    private var packetsThisSecond = 0
    private var packetRateWindowStart = Date()
    private var lastPulseSampleAt = Date.distantPast

    override init() {
        super.init()
        categoryOverrides = Self.loadOverrides()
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
        // 127 means RSSI unavailable. Drop non-physical readings so the baseline stays honest.
        guard Self.isValidRSSI(rssi) else { return }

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
        let isFastPair = Self.advertisementHasService(advertisementData, uuid: "FE2C")
        let mfgData = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data
        let mfgBytes = mfgData.map { [UInt8]($0) } ?? []
        let mfgHex = Self.formatMfgHex(mfgBytes)
        let serviceUUIDs = Self.serviceUUIDStrings(advertisementData)
        let isConnectable = (advertisementData[CBAdvertisementDataIsConnectable] as? NSNumber)?.boolValue ?? false
        let appearance = Self.advertisementAppearance(advertisementData)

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
            if !mfgBytes.isEmpty {
                d.manufacturerBytes = mfgBytes
                d.mfgHex = mfgHex
            }
            if !serviceUUIDs.isEmpty { d.serviceUUIDs = serviceUUIDs }
            d.isConnectable = d.isConnectable || isConnectable
            if let appearance { d.appearance = appearance }
            d.packetCount += 1
            d.rssiWindow.append(rssi)
            let extraRSSI = d.rssiWindow.count - 10
            if extraRSSI > 0 { d.rssiWindow.removeFirst(extraRSSI) }
            d.categoryOverride = categoryOverrides[id]
            d.lastSeen = now
            d.payloadFingerprint = Self.payloadFingerprint(for: d)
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
            updateLiveSignal(&d, rssi: rssi, now: now)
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
            d.manufacturerBytes = mfgBytes
            d.mfgHex = mfgHex
            d.serviceUUIDs = serviceUUIDs
            d.isConnectable = isConnectable
            d.appearance = appearance
            d.packetCount = 1
            d.rssiWindow = [rssi]
            d.categoryOverride = categoryOverrides[id]
            d.currentRSSI = rssi
            d.baselineRSSI = rssi
            Self.applyCategory(&d)
            d.payloadFingerprint = Self.payloadFingerprint(for: d)
            updateLiveSignal(&d, rssi: rssi, now: now)
            recordMappingSample(&d, rssi: rssi)
            store[id] = d
        }
        notePacket(now: now)
        publishThrottled()
    }

    static func isValidRSSI(_ rssi: Float) -> Bool {
        rssi.isFinite && rssi != 127 && rssi < 0 && rssi > -110
    }

    /// Sensitivity 2 dBm → 2 dBm tripwire dip; 10 dBm → 6 dBm dip.
    static func tripwireDipThreshold(sensitivity: Float) -> Float {
        let s = min(max(sensitivity, 2), 10)
        return 2 + (s - 2) * 0.5
    }

    private func notePacket(now: Date) {
        packetsThisSecond += 1
        if now.timeIntervalSince(packetRateWindowStart) >= 1.0 {
            packetRate = packetsThisSecond
            packetsThisSecond = 0
            packetRateWindowStart = now
        }
    }

    /// Rolling 2.5 s baseline, live delta, jitter, spike/dip and tripwire triggers.
    private func updateLiveSignal(_ device: inout Device, rssi: Float, now: Date) {
        device.currentRSSI = rssi
        device.timedRSSI.append(BLERSSISample(time: now, rssi: rssi))
        let cutoff = now.addingTimeInterval(-Self.baselineWindow)
        device.timedRSSI.removeAll { $0.time < cutoff }
        if device.timedRSSI.count > 80 {
            device.timedRSSI.removeFirst(device.timedRSSI.count - 80)
        }

        let window = device.timedRSSI.map(\.rssi).filter { Self.isValidRSSI($0) }
        device.rssiJitter = Self.standardDeviation(window)

        let age = now.timeIntervalSince(device.firstSeen)
        let holding = now < device.triggerHoldUntil || device.triggerLevel > 0.2
        if !holding {
            let baselineCutoff = now.addingTimeInterval(-0.35)
            let older = device.timedRSSI.filter { $0.time < baselineCutoff }.map(\.rssi).filter { Self.isValidRSSI($0) }
            if older.count >= 2 {
                device.baselineRSSI = older.reduce(0, +) / Float(older.count)
            } else if window.count >= 2 {
                let head = Array(window.dropLast())
                device.baselineRSSI = head.reduce(0, +) / Float(max(head.count, 1))
            } else {
                device.baselineRSSI = rssi
            }
        }
        device.rssiDelta = rssi - device.baselineRSSI
        device.baselineReady = age >= Self.baselineWarmup && window.count >= 3

        let stationary = device.rssiJitter < 1.8 && Self.rssiRange(window) < 4.0
        device.isTripwireAnchor = device.baselineReady
            && stationary
            && !device.isPhoneDevice
            && !device.isFriend
            && device.category != .phone
        device.isStationaryMuted = age >= Self.stationaryMuteWindow
            && device.baselineReady
            && stationary
            && !device.isPhoneDevice
            && !device.isFriend
            && device.category != .phone

        guard device.baselineReady else {
            decayTrigger(&device, now: now)
            return
        }

        let threshold = min(max(triggerThresholdDBm, 2), 10)
        let spikeOrDip = abs(device.rssiDelta) >= threshold
        let tripwireDip = tripwireEnabled
            && device.isTripwireAnchor
            && device.rssiDelta <= -Self.tripwireDipThreshold(sensitivity: threshold)

        if spikeOrDip || tripwireDip {
            let rising = !device.isTriggered
            device.triggerHoldUntil = now.addingTimeInterval(Self.triggerHold)
            device.triggerLevel = 1
            device.isTriggered = true
            device.lastTriggerAt = now
            if rising {
                triggerEventCount += 1
                lastTriggerLabel = displayName(for: device)
                lastTriggerDelta = device.rssiDelta
                if tripwireDip {
                    tripwireDipCount += 1
                    lastTripwireDipLabel = displayName(for: device)
                    lastTripwireDipDelta = device.rssiDelta
                }
            }
        } else {
            decayTrigger(&device, now: now)
        }
    }

    private func decayTrigger(_ device: inout Device, now: Date) {
        if now < device.triggerHoldUntil {
            device.triggerLevel = 1
            device.isTriggered = true
            return
        }
        if device.triggerLevel > 0 {
            let elapsed = now.timeIntervalSince(device.triggerHoldUntil)
            let remain = 1 - Float(elapsed / Self.triggerDecay)
            device.triggerLevel = max(0, min(1, remain))
        }
        device.isTriggered = device.triggerLevel > 0.12
        if !device.isTriggered { device.triggerLevel = 0 }
    }

    /// Called from the HUD tick so holds decay even between advertisements.
    func tickLiveSignals() {
        let now = Date()
        var anchors = 0
        var muted = 0
        var active = 0
        var peak: Float = 0
        var focusedDelta: Float? = nil
        for (id, device) in store {
            var updated = device
            decayTrigger(&updated, now: now)
            if updated.isTripwireAnchor { anchors += 1 }
            if updated.isStationaryMuted { muted += 1 }
            if updated.isTriggered { active += 1 }
            if let focusedDeviceID, id == focusedDeviceID {
                focusedDelta = updated.rssiDelta
            }
            let mag = abs(updated.rssiDelta)
            if mag > abs(peak) { peak = updated.rssiDelta }
            store[id] = updated
        }
        tripwireAnchorCount = anchors
        stationaryMutedCount = muted
        activeTriggerCount = active
        let sample = focusedDelta ?? peak
        livePeakDelta = sample
        if now.timeIntervalSince(lastPulseSampleAt) >= 0.08 {
            lastPulseSampleAt = now
            deltaPulse.append(sample)
            if deltaPulse.count > pulseLimit {
                deltaPulse.removeFirst(deltaPulse.count - pulseLimit)
            }
        }
        publishThrottled()
    }

    private static func standardDeviation(_ values: [Float]) -> Float {
        guard values.count >= 2 else { return 0 }
        let mean = values.reduce(0, +) / Float(values.count)
        let varSum = values.reduce(Float(0)) { $0 + ($1 - mean) * ($1 - mean) }
        return sqrt(varSum / Float(values.count))
    }

    private static func rssiRange(_ values: [Float]) -> Float {
        guard let mn = values.min(), let mx = values.max() else { return 0 }
        return mx - mn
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
        device.samples.append(BLEMapSample(cameraWorldPosition: origin, rssi: Double(rssi), estimatedDistance: dist, cameraYaw: currentYaw))
        if device.samples.count > 28 {
            device.samples.removeFirst(device.samples.count - 28)
        }
        tryMap(&device)
    }

    private func tryMap(_ device: inout Device) {
        let positions = device.samples.map { $0.cameraWorldPosition }
        let spread = Self.baselineSpread(positions)
        let headingBins = Self.headingBinCount(device.samples)
        device.positionConfidence = Self.partialConfidence(sampleCount: device.samples.count,
                                                           packetCount: device.packetCount,
                                                           spread: spread,
                                                           headingBins: headingBins,
                                                           residual: device.mapResidual)

        // Keep the AR scene clear while readings are still noisy or under-sampled.
        let enoughGeometry = device.samples.count >= 8
            && device.packetCount >= 12
            && spread >= 1.15
            && headingBins >= 3
        guard enoughGeometry else {
            if device.positionLocked, let locked = device.lockedWorldPosition {
                device.mappedWorldPosition = locked
                device.worldPosition = locked
                device.isMapped = true
            } else {
                device.isMapped = false
                device.mappedWorldPosition = nil
                device.worldPosition = nil
            }
            return
        }
        guard let peakCam = device.peakCameraPosition ?? positions.last else { return }
        let peakSample = device.samples.max(by: { $0.rssi < $1.rssi })
        let dist = peakSample?.estimatedDistance ?? 1.5
        let forward = device.peakForward ?? SIMD3<Float>(0, 0, -1)
        let seed = peakCam + forward * dist
        guard let result = Self.trilaterate(samples: device.samples, seed: seed) else { return }
        let previousResidual = device.mapResidual
        device.positionConfidence = Self.partialConfidence(sampleCount: device.samples.count,
                                                           packetCount: device.packetCount,
                                                           spread: spread,
                                                           headingBins: headingBins,
                                                           residual: result.residual)
        let high = result.residual.isFinite
            && result.residual <= Self.highConfidenceResidual
            && device.positionConfidence >= Self.highConfidenceThreshold
        guard high else {
            if device.positionLocked, let locked = device.lockedWorldPosition {
                device.mappedWorldPosition = locked
                device.worldPosition = locked
                device.isMapped = true
            } else {
                device.isMapped = false
                device.mappedWorldPosition = nil
                device.worldPosition = nil
            }
            return
        }

        if device.positionLocked, let locked = device.lockedWorldPosition {
            let jump = simd_distance(locked, result.position)
            // Only nudge a locked box when the new solve is clearly better and stays nearby.
            if result.residual < previousResidual * 0.92, jump.isFinite, jump <= 0.28 {
                let blended = locked + (result.position - locked) * 0.22
                if blended.x.isFinite, blended.y.isFinite, blended.z.isFinite {
                    device.lockedWorldPosition = blended
                    device.mappedWorldPosition = blended
                    device.worldPosition = blended
                    device.mapResidual = min(device.mapResidual, result.residual)
                }
            } else {
                device.mappedWorldPosition = locked
                device.worldPosition = locked
                device.mapResidual = previousResidual
            }
            device.isMapped = true
            device.positionLocked = true
            return
        }
        device.positionLocked = true
        device.lockedWorldPosition = result.position
        device.mappedWorldPosition = result.position
        device.worldPosition = result.position
        device.isMapped = true
        device.mapResidual = result.residual
    }

    private static func headingBinCount(_ samples: [BLEMapSample]) -> Int {
        var bins = Set<Int>()
        for sample in samples {
            guard sample.cameraYaw.isFinite else { continue }
            var yaw = sample.cameraYaw
            while yaw < 0 { yaw += 2 * Float.pi }
            while yaw >= 2 * Float.pi { yaw -= 2 * Float.pi }
            bins.insert(Int(yaw / (Float.pi / 4)))
        }
        return bins.count
    }

    private static func partialConfidence(sampleCount: Int, packetCount: Int, spread: Float, headingBins: Int, residual: Float) -> Float {
        let sampleScore = min(1, Float(sampleCount) / 10)
        let packetScore = min(1, Float(packetCount) / 16)
        let spreadScore = min(1, max(spread, 0) / 1.5)
        let headingScore = min(1, Float(headingBins) / 3)
        let residualScore: Float
        if residual.isFinite, residual < 0.9 {
            residualScore = max(0, 1 - residual / 0.9)
        } else {
            residualScore = 0
        }
        let value = 0.20 * sampleScore + 0.15 * packetScore + 0.20 * spreadScore + 0.20 * headingScore + 0.25 * residualScore
        return min(max(value, 0), 1)
    }

    /// Called from the HUD tick so walking continues to collect samples between packets.
    func refineWorldPositions() {
        for (id, device) in store {
            var updated = device
            recordMappingSample(&updated, rssi: updated.smoothedRSSI)
            store[id] = updated
        }
        publishThrottled()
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
    private static func trilaterate(samples: [BLEMapSample], seed: SIMD3<Float>) -> (position: SIMD3<Float>, residual: Float)? {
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
        guard bestCost.isFinite, best.x.isFinite, best.y.isFinite, best.z.isFinite else { return nil }
        var errSum: Float = 0
        var weightSum: Float = 0
        for s in samples {
            let err = abs(simd_distance(best, s.cameraWorldPosition) - s.estimatedDistance)
            let weight = Float(max(0.2, (s.rssi + 100.0) / 55.0))
            errSum += weight * err
            weightSum += weight
        }
        let residual = weightSum > 0 ? errSum / weightSum : Float.greatestFiniteMagnitude
        guard residual.isFinite else { return nil }
        return (best, residual)
    }

    static func applyCategory(_ device: inout Device) {
        let scored = scorePhone(device)
        device.phoneScore = scored.score
        device.phoneTriggers = scored.triggers
        if let override = device.categoryOverride {
            device.category = override
        } else {
            device.category = classify(device, score: scored.score)
        }
        device.isPhoneDevice = device.category == .phone || (device.isFriend && device.categoryOverride == nil)
    }

    static func classify(_ device: Device, score: Int) -> DeviceCategory {
        if device.isFriend { return .phone }
        if isTVAudioDisqualified(device) { return .tvAudio }
        let lowered = (device.name ?? "").lowercased()
        let laptopHints = ["macbook", "imac", "mac mini", "mac studio", "ipad", "laptop", "desktop", "surface", "thinkpad", "victus"]
        let routerHints = ["eero", "orbi", "unifi", "netgear", "asus", "linksys", "tp-link", "tplink", "starlink", "router", "gateway"]
        if containsAny(lowered, laptopHints) || device.manufacturerID == 0x0006 { return .laptop }
        if containsAny(lowered, routerHints) { return .routerOther }
        if device.manufacturerID == 0x0075 && !isSamsungPhone(device) {
            return isStationary(device) ? .tvAudio : .routerOther
        }
        if score >= 2 { return .phone }
        return .routerOther
    }

    static func isSamsungPhone(_ device: Device) -> Bool {
        let lowered = (device.name ?? "").lowercased()
        let phoneNames = ["galaxy", "sm-", "phone", "note", "fold", "flip", "ultra"]
        if containsAny(lowered, phoneNames) { return true }
        let hasPhoneService = device.isFastPair
            || device.serviceUUIDs.contains(where: { $0.uppercased().contains("FE2C") || $0.uppercased().contains("FEF3") })
        let subtype = device.manufacturerBytes.count >= 3 ? device.manufacturerBytes[2] : 0
        let tvSubtype = subtype == 0x42 || subtype == 0x09
        return hasPhoneService && !tvSubtype && !isTVAudioDisqualified(device)
    }

    static func isStationary(_ device: Device) -> Bool {
        let finite = device.rssiWindow.filter { $0.isFinite }
        guard finite.count >= 4, let mn = finite.min(), let mx = finite.max() else { return true }
        return (mx - mn) < 5
    }

    static func isTVAudioDisqualified(_ device: Device) -> Bool {
        let lowered = (device.name ?? "").lowercased()
        let tvHints = ["[tv]", "tv", "qled", "oled", "uhd", "crystal", "frame", "soundbar", "roku", "sonos", "apple tv", "firetv", "fire tv", "chromecast", "bravia", "vizio", "lg webos", "homepod", "echo", "bose", "jbl", "airpods", "airpod", "beats", "headphones"]
        if containsAny(lowered, tvHints) { return true }
        if device.manufacturerID == 0x0075, device.manufacturerBytes.count >= 3 {
            let subtype = device.manufacturerBytes[2]
            if subtype == 0x42 || subtype == 0x09 { return true }
        }
        if device.manufacturerID == 0x004C, device.manufacturerBytes.count >= 3 {
            let type = device.manufacturerBytes[2]
            if type == 0x09 { return true } // AirPlay / Apple TV target
            if type == 0x07 { return true } // AirPods / Beats proximity pairing
        }
        return false
    }

    static func scorePhone(_ device: Device) -> (score: Int, triggers: [String]) {
        if isTVAudioDisqualified(device) { return (0, []) }
        var score = 0
        var triggers: [String] = []
        let lowered = (device.name ?? "").lowercased()
        let applePhoneTypes: Set<UInt8> = [0x10, 0x0F, 0x05, 0x0C, 0x12, 0x14]
        if device.manufacturerID == 0x004C, device.manufacturerBytes.count >= 3,
           applePhoneTypes.contains(device.manufacturerBytes[2]) {
            score += 2
            triggers.append(String(format: "Apple 0x%02X", device.manufacturerBytes[2]))
        }

        let androidServices = ["FE2C", "FEF3", "FE9F", "FD6F"]
        let hasAndroidService = device.serviceUUIDs.contains(where: { uuid in
            androidServices.contains(where: { uuid.uppercased().contains($0) })
        })
        if hasAndroidService || device.isFastPair || device.manufacturerID == 0x00E0 {
            score += 2
            triggers.append("Android BLE")
        } else if device.manufacturerID == 0x0075 && isSamsungPhone(device) {
            score += 2
            triggers.append("Samsung Mobile")
        }

        let phoneHints = ["iphone", "galaxy", "pixel", "oneplus", "xiaomi", "redmi", "motorola", "nothing", "android", "'s phone"]
        if containsAny(lowered, phoneHints) || device.appearance == 0x0040 {
            score += 2
            triggers.append("Phone Name/App")
        }

        if device.rssiWindow.count >= 4 {
            let finite = device.rssiWindow.filter { $0.isFinite }
            if let mn = finite.min(), let mx = finite.max(), (mx - mn) >= 5 {
                score += 1
                triggers.append("RSSI Motion")
            }
        }

        let mobileSignature = device.isApple || device.manufacturerID == 0x00E0 || device.manufacturerID == 0x0075 || device.isFastPair
        if mobileSignature && (device.isConnectable || device.txPower != nil) {
            score += 1
            triggers.append("Mobile Beacon")
        }
        if device.isFriend {
            score += 2
            triggers.append("RoomPulse Friend")
        }
        return (score, triggers)
    }

    private static func containsAny(_ text: String, _ hints: [String]) -> Bool {
        hints.contains(where: { text.contains($0) })
    }

    private static func advertisementHasService(_ advertisementData: [String: Any], uuid: String) -> Bool {
        let target = CBUUID(string: uuid)
        let lists: [[CBUUID]] = [
            (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID]) ?? [],
            (advertisementData[CBAdvertisementDataOverflowServiceUUIDsKey] as? [CBUUID]) ?? []
        ]
        return lists.contains(where: { $0.contains(target) })
    }

    private static func serviceUUIDStrings(_ advertisementData: [String: Any]) -> [String] {
        let lists: [[CBUUID]] = [
            (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID]) ?? [],
            (advertisementData[CBAdvertisementDataOverflowServiceUUIDsKey] as? [CBUUID]) ?? []
        ]
        var out: [String] = []
        for list in lists {
            for uuid in list where !out.contains(uuid.uuidString) {
                out.append(uuid.uuidString)
            }
        }
        return out
    }

    private static func advertisementAppearance(_ advertisementData: [String: Any]) -> UInt16? {
        if let n = advertisementData["kCBAdvDataAppearance"] as? NSNumber { return n.uint16Value }
        if let data = advertisementData["kCBAdvDataAppearance"] as? Data, data.count >= 2 {
            let bytes = [UInt8](data)
            return UInt16(bytes[0]) | (UInt16(bytes[1]) << 8)
        }
        return nil
    }

    static func formatMfgHex(_ bytes: [UInt8]) -> String {
        guard bytes.count >= 2 else { return "" }
        let company = UInt16(bytes[0]) | (UInt16(bytes[1]) << 8)
        let rest = bytes.dropFirst(2).map { String(format: "%02X", $0) }.joined(separator: " ")
        if rest.isEmpty { return String(format: "%04X", company) }
        return String(format: "%04X: %@", company, rest)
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
        if device.category == .tvAudio, device.manufacturerID == 0x0075 { return "Samsung TV" }
        if device.manufacturerID == 0x004C, device.manufacturerBytes.count >= 3 {
            return String(format: "iPhone/Apple (0x%02X)", device.manufacturerBytes[2])
        }
        if device.isFastPair || device.serviceUUIDs.contains(where: { $0.uppercased().contains("FE2C") }) {
            return "Android (FE2C)"
        }
        if device.serviceUUIDs.contains(where: { $0.uppercased().contains("FEF3") || $0.uppercased().contains("FE9F") }) {
            return "Android (Nearby)"
        }
        if device.isApple { return device.appleKind }
        if device.manufacturerFallback != "BLE Device" { return device.manufacturerFallback }
        let short = device.id.uuidString.replacingOccurrences(of: "-", with: "")
        let suffix = short.suffix(4)
        return "BLE-\(suffix)"
    }

    func setCategoryOverride(_ id: UUID, category: DeviceCategory?) {
        if let category {
            categoryOverrides[id] = category
        } else {
            categoryOverrides.removeValue(forKey: id)
        }
        persistOverrides()
        if var device = store[id] {
            device.categoryOverride = category
            Self.applyCategory(&device)
            store[id] = device
            publish(force: true)
        }
    }

    func bleLogText() -> String {
        let rows = devices.sorted { $0.smoothedRSSI > $1.smoothedRSSI }
        var lines = ["RoomPulse BLE Log", "devices: \(rows.count)"]
        for d in rows {
            let name = displayName(for: d)
            let triggers = d.phoneTriggers.isEmpty ? "-" : d.phoneTriggers.joined(separator: ", ")
            let services = d.serviceUUIDs.isEmpty ? "-" : d.serviceUUIDs.joined(separator: ",")
            let mfg = d.mfgHex.isEmpty ? "-" : d.mfgHex
            lines.append("\(name) | \(d.category.badge) | score \(d.phoneScore) | \(triggers) | mfg \(mfg) | svc \(services) | \(String(format: "%.0f", d.smoothedRSSI)) dBm | Δ\(String(format: "%+.1f", d.rssiDelta)) | jit \(String(format: "%.1f", d.rssiJitter)) | pkts \(d.packetCount)\(d.isTriggered ? " | TRIGGER" : "")")
        }
        return lines.joined(separator: "\n")
    }

    private static func loadOverrides() -> [UUID: DeviceCategory] {
        guard let raw = UserDefaults.standard.dictionary(forKey: "roompulse.bleCategoryOverride") as? [String: String] else { return [:] }
        var out: [UUID: DeviceCategory] = [:]
        for (key, value) in raw {
            if let id = UUID(uuidString: key), let category = DeviceCategory(rawValue: value) {
                out[id] = category
            }
        }
        return out
    }

    private func persistOverrides() {
        var raw: [String: String] = [:]
        for (id, category) in categoryOverrides {
            raw[id.uuidString] = category.rawValue
        }
        UserDefaults.standard.set(raw, forKey: overrideDefaultsKey)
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
        tickLiveSignals()
        if store.count != before { publish(force: true) }
    }

    private func publishThrottled() {
        let now = Date()
        if now.timeIntervalSince(lastPublishAt) >= publishInterval {
            publish(force: true)
            return
        }
        guard !publishScheduled else { return }
        publishScheduled = true
        let delay = max(0.05, publishInterval - now.timeIntervalSince(lastPublishAt))
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self = self else { return }
            self.publishScheduled = false
            self.publish(force: true)
        }
    }

    private func publish(force: Bool = false) {
        if !force {
            publishThrottled()
            return
        }
        lastPublishAt = Date()
        devices = store.values
            .sorted {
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
                                worldPosition: d.positionLocked ? d.lockedWorldPosition : nil,
                                relativeDirection: nil,
                                rssi: d.smoothedRSSI,
                                lastSeen: d.lastSeen,
                                isApple: d.isApple,
                                isPhoneDevice: d.isPhoneDevice,
                                isMapped: d.positionLocked,
                                category: d.category,
                                bleID: d.id,
                                rssiDelta: d.rssiDelta,
                                rssiJitter: d.rssiJitter,
                                isTriggered: d.isTriggered,
                                triggerLevel: d.triggerLevel,
                                isTripwireAnchor: d.isTripwireAnchor)
        }
    }

    /// Best available world position for a live BLE ping: locked triangulation first,
    /// then a peak-heading estimate so raw spam mode can draw every device immediately.
    func estimatedWorldPosition(for device: Device) -> SIMD3<Float>? {
        if device.positionLocked, let locked = device.lockedWorldPosition, isFinite(locked) {
            return locked
        }
        if let mapped = device.mappedWorldPosition, isFinite(mapped) {
            return mapped
        }
        if let world = device.worldPosition, isFinite(world) {
            return world
        }
        let dist = Self.estimateDistance(rssi: device.smoothedRSSI, txPower: device.txPower, exponent: pathLossExponent)
        guard dist.isFinite, dist > 0 else { return nil }
        if let peak = device.peakCameraPosition, isFinite(peak) {
            var forward = device.peakForward ?? SIMD3<Float>(0, 0, -1)
            if let yaw = device.peakYaw, yaw.isFinite {
                forward = SensorMath.direction(forYaw: yaw)
            }
            let flen = simd_length(forward)
            if flen > 1e-4 {
                let point = peak + (forward / flen) * dist
                if isFinite(point) { return point }
            }
        }
        if let yaw = device.peakYaw, yaw.isFinite {
            let origin = SensorMath.cameraPosition(cameraTransform)
            guard isFinite(origin) else { return nil }
            let point = origin + SensorMath.direction(forYaw: yaw) * dist
            if isFinite(point) { return point }
        }
        let origin = SensorMath.cameraPosition(cameraTransform)
        guard isFinite(origin) else { return nil }
        let point = origin + SensorMath.cameraForward(cameraTransform) * dist
        return isFinite(point) ? point : nil
    }

    private func isFinite(_ p: SIMD3<Float>) -> Bool {
        p.x.isFinite && p.y.isFinite && p.z.isFinite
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

    static func payloadFingerprint(for device: Device) -> String {
        let company = device.manufacturerID.map { String(format: "%04X", $0) } ?? "----"
        let continuity = device.appleContinuityType.map { String(format: "%02X", $0) } ?? "--"
        let name = (device.name ?? "").lowercased()
        let services = device.serviceUUIDs.map { $0.uppercased() }.sorted().joined(separator: ",")
        let prefix: String
        if device.manufacturerBytes.count >= 4 {
            prefix = device.manufacturerBytes.prefix(6).map { String(format: "%02X", $0) }.joined()
        } else {
            prefix = device.mfgHex
        }
        return "\(company)|\(continuity)|\(name)|\(services)|\(prefix)"
    }

    func isPhoneFinderCandidate(_ device: Device) -> Bool {
        if device.isFriend { return true }
        if device.categoryOverride == .phone { return true }
        if device.isStationaryMuted { return false }
        if Self.isTVAudioDisqualified(device) { return false }
        if device.isPhoneDevice || device.category == .phone { return true }
        if device.manufacturerID == 0x004C {
            let phoneTypes: Set<UInt8> = [0x05, 0x0C, 0x0E, 0x0F, 0x10, 0x12, 0x14]
            if let type = device.appleContinuityType, phoneTypes.contains(type) { return true }
            if device.isApple && !Self.isTVAudioDisqualified(device) { return device.phoneScore >= 2 }
        }
        if device.isFastPair || device.manufacturerID == 0x00E0 { return true }
        if device.manufacturerID == 0x0075 && Self.isSamsungPhone(device) { return true }
        let androidServices = ["FE2C", "FEF3", "FE9F", "FD6F"]
        if device.serviceUUIDs.contains(where: { uuid in
            androidServices.contains(where: { uuid.uppercased().contains($0) })
        }) { return true }
        return false
    }

    /// Top 1–3 strongest / most active phones after stationary gadgets are muted.
    func phoneFinderDevices(limit: Int = 3) -> [Device] {
        let cap = min(max(limit, 1), 3)
        return devices
            .filter { isPhoneFinderCandidate($0) }
            .sorted { lhs, rhs in
                if lhs.isTriggered != rhs.isTriggered { return lhs.isTriggered }
                if abs(lhs.rssiDelta) != abs(rhs.rssiDelta) { return abs(lhs.rssiDelta) > abs(rhs.rssiDelta) }
                return lhs.smoothedRSSI > rhs.smoothedRSSI
            }
            .prefix(cap)
            .map { $0 }
    }

    /// Build 8: longer candidate list so PHONE FINDER can pick the actual lost phone.
    func finderCandidatePhones(limit: Int = 12) -> [Device] {
        let cap = min(max(limit, 1), 16)
        return devices
            .filter { isPhoneFinderCandidate($0) }
            .sorted { $0.smoothedRSSI > $1.smoothedRSSI }
            .prefix(cap)
            .map { $0 }
    }

    func tripwireAnchors() -> [Device] {
        devices.filter { $0.isTripwireAnchor || $0.isStationaryMuted }
            .sorted { $0.smoothedRSSI > $1.smoothedRSSI }
    }

    func armTapNearLock() {
        tapNearLockArmed = true
        tapNearLockProgress = 0
        tapNearLockStatus = "Hold next to the phone · need > -50 dBm"
        tapNearCandidateID = nil
        tapNearStartedAt = nil
    }

    func cancelTapNearLock() {
        tapNearLockArmed = false
        tapNearLockProgress = 0
        tapNearLockStatus = ""
        tapNearCandidateID = nil
        tapNearStartedAt = nil
    }

    /// Returns a device ID once an ultra-close BLE signature has been held for ~2 s.
    func tickTapNearLock() -> UUID? {
        guard tapNearLockArmed else { return nil }
        let now = Date()
        let closeAll = store.values
            .filter { max($0.currentRSSI, $0.smoothedRSSI) > Self.tapNearRSSI }
        let closePhones = closeAll.filter { isPhoneFinderCandidate($0) || $0.isFriend || $0.category == .phone }
        let close = (closePhones.isEmpty ? closeAll : closePhones)
            .sorted { max($0.currentRSSI, $0.smoothedRSSI) > max($1.currentRSSI, $1.smoothedRSSI) }
        guard let best = close.first else {
            tapNearCandidateID = nil
            tapNearStartedAt = nil
            tapNearLockProgress = 0
            tapNearLockStatus = "Need > -50 dBm · hold closer"
            return nil
        }
        if tapNearCandidateID != best.id {
            tapNearCandidateID = best.id
            tapNearStartedAt = now
            tapNearLockProgress = 0
            tapNearLockStatus = "Locking \(displayName(for: best))"
            return nil
        }
        let started = tapNearStartedAt ?? now
        let elapsed = now.timeIntervalSince(started)
        tapNearLockProgress = Float(min(max(elapsed / Self.tapNearHold, 0), 1))
        tapNearLockStatus = String(format: "Hold %.1fs · %.0f dBm", max(0, Self.tapNearHold - elapsed), best.smoothedRSSI)
        guard elapsed >= Self.tapNearHold else { return nil }
        tapNearLockArmed = false
        tapNearLockProgress = 1
        lockedFingerprint = best.payloadFingerprint
        lastLockedRSSIForRematch = best.smoothedRSSI
        tapNearLockStatus = "Locked \(displayName(for: best))"
        tapNearCandidateID = nil
        tapNearStartedAt = nil
        return best.id
    }

    func rememberLockFingerprint(for id: UUID?) {
        guard let id, let device = store[id] else {
            lockedFingerprint = nil
            return
        }
        lockedFingerprint = device.payloadFingerprint
        lastLockedRSSIForRematch = device.smoothedRSSI
    }

    /// If a locked peripheral UUID drops, rematch by Continuity / payload fingerprint.
    func rematchLockedDevice(_ id: UUID?) -> UUID? {
        guard let id else { return nil }
        if store[id] != nil { return id }
        guard let fingerprint = lockedFingerprint, !fingerprint.isEmpty else { return nil }
        let matches = store.values.filter { $0.payloadFingerprint == fingerprint }
        if let exact = matches.max(by: { $0.smoothedRSSI < $1.smoothedRSSI }) {
            return exact.id
        }
        let parts = fingerprint.split(separator: "|", omittingEmptySubsequences: false)
        guard parts.count >= 2 else { return nil }
        let company = String(parts[0])
        let continuity = String(parts[1])
        let loose = store.values.filter { device in
            let c = device.manufacturerID.map { String(format: "%04X", $0) } ?? "----"
            let t = device.appleContinuityType.map { String(format: "%02X", $0) } ?? "--"
            return c == company && t == continuity
        }
        return loose.min(by: {
            abs($0.smoothedRSSI - lastLockedRSSIForRematch) < abs($1.smoothedRSSI - lastLockedRSSIForRematch)
        })?.id
    }

    func clearLockedPositions() {
        for (id, device) in store {
            var updated = device
            updated.positionLocked = false
            updated.lockedWorldPosition = nil
            updated.isMapped = false
            updated.mappedWorldPosition = nil
            updated.worldPosition = nil
            updated.samples.removeAll()
            updated.positionConfidence = 0
            updated.mapResidual = .greatestFiniteMagnitude
            store[id] = updated
        }
        publish(force: true)
    }

    func rescan() {
        cancelTapNearLock()
        clearLockedPositions()
        stopScan()
        startScanIfPossible()
    }
}
