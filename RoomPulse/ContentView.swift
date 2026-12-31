import SwiftUI
import ARKit
import Combine
import simd
import UIKit

struct ReticleItem: Identifiable {
    let id: String
    let kind: TargetKind
    let text: String
    let point: CGPoint
    let behind: Bool
    let distance: Float
    let highlighted: Bool
    let rssi: Float?
    let isPhoneDevice: Bool
    let showsLabel: Bool
    let compactLabel: Bool
    let isLocked: Bool
    var isTriggered: Bool = false
    var triggerLevel: Float = 0
}

final class AppModel: ObservableObject {
    let ar = ARLiDARManager()
    let ble = BLEScannerManager()
    let uwb = UWBTrackerManager()
    let sonar = AcousticSonarManager()
    let beacon = BLEBeaconManager()
    let env = EnvironmentSensorManager()
    let fusion = SensorFusionManager()
    let rf = RFHeatmapManager()
    let finder = PhoneFinderManager()
    /// Round 4: single source of truth for all toggles and sliders.
    let settings = ModMenuSettings()
    private var settingsSub: AnyCancellable?
    @Published var friendPingVisible = false
    @Published var friendPingName = ""
    @Published var friendPingFlashID = 0
    private var lastSeenPingTrigger = 0
    private var lastSeenAnomalyCount = 0
    private var fusionTick = 0

    // Round 4: these mirror ModMenuSettings (kept for existing HUD code).
    var bleOn: Bool { settings.bleScanEnabled }
    var uwbOn: Bool { settings.uwbEnabled }
    var sonarOn: Bool { settings.sonarEnabled }
    var autoMagMarkers: Bool { settings.autoPinMagMarkers }
    @Published var reticles: [ReticleItem] = []
    @Published var blips: [RadarBlip] = []
    @Published var motionBlips: [RadarBlip] = []
    @Published var motionRadarTriggered = false
    @Published var motionRadarFooter = "--.-m"
    @Published var targets: [SensorTarget] = []
    @Published var lockedTargetID: String? = nil
    @Published var lockedDeviceID: UUID? = nil
    @Published var lockedWalkHint: String? = nil
    var soundEnabled: Bool { settings.soundEnabled }
    var pingSoundEnabled: Bool { settings.soundEnabled }
    @Published var lockTrendCloser: Bool? = nil
    @Published var ignoredDeviceIDs: Set<UUID> = []
    @Published var wallArrowAngle: Double? = nil
    @Published var wallArrowCloser: Bool? = nil
    @Published var pulseScannerOpen = false
    private var lastLockedRSSI: Float? = nil
    private var lastProximityPingAt: Date = .distantPast
    private var lastSeenMicroPulseCount = 0
    private var lastSeenTriggerEventCount = 0
    private var lastHapticAt = Date.distantPast
    private let triggerHaptic = UIImpactFeedbackGenerator(style: .heavy)

    private var started = false

    init() {
        ar.onFrame = { [weak self] t in
            guard let self = self else { return }
            self.ble.currentYaw = SensorMath.cameraYaw(t)
            self.ble.cameraTransform = t
            self.uwb.cameraTransform = t
        }
        rf.attach(ar: ar)
        uwb.onFinderPing = { [weak self] in
            self?.finder.handleIncomingFinderPing()
            self?.objectWillChange.send()
        }
        ignoredDeviceIDs = Self.loadIgnoredIDs()
        AppAudio.setMuted(true)
        // Apply settings after any change has been stored (objectWillChange fires before the change).
        settingsSub = settings.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self = self else { return }
                self.applySettings()
                self.objectWillChange.send()
            }
        applySettings()
    }

    /// Round 4: push every ModMenuSettings value into the managers. Idempotent, so it is safe
    /// to call on every change; toggles only restart a sensor when its state actually differs.
    func applySettings() {
        let s = settings
        if ar.meshVisible != s.lidarMeshEnabled { ar.meshVisible = s.lidarMeshEnabled }
        ar.barometerKeepsMesh = s.barometerEnabled || pulseScannerOpen
        ar.movementDetectionEnabled = pulseScannerOpen
        if ar.meshViewMode != s.meshView { ar.setMeshViewMode(s.meshView) }
        ar.setMeshOpacity(s.meshOpacity)
        ar.orbTapEnabled = s.orbTapEnabled
        ar.orbLaunchSpeed = s.orbLaunchSpeed
        ar.orbRestitution = s.orbRestitution
        ar.setRFCloudOpacity(s.rfCloudOpacity)

        if ble.enabled != s.bleScanEnabled { ble.enabled = s.bleScanEnabled }
        if ble.filterMode != s.bleFilter { ble.filterMode = s.bleFilter }
        ble.smoothingAlpha = Float(s.bleSmoothing)
        ble.pathLossExponent = Float(s.blePathLossExponent)
        ble.triggerThresholdDBm = Float(s.bleTriggerThresholdDBm)
        ble.tripwireEnabled = s.bleTripwireEnabled
        ble.focusedDeviceID = lockedDeviceID

        if beacon.txEnabled != s.beaconTxEnabled { beacon.txEnabled = s.beaconTxEnabled }
        beacon.pingBurstCount = s.pingBurstCount

        let uwbWanted = s.uwbEnabled || s.beFoundEnabled
        if uwb.enabled != uwbWanted {
            uwb.enabled = uwbWanted
        } else if started && uwbWanted {
            uwb.start()
        }
        if uwb.beFoundEnabled != s.beFoundEnabled {
            uwb.setBeFound(s.beFoundEnabled)
        }

        sonar.chirpGain = s.sonarChirpGain
        sonar.sensitivity = s.sonarSensitivity
        if started {
            if s.sonarEnabled && !sonar.running { sonar.start() }
            if !s.sonarEnabled && sonar.running { sonar.stop() }
        }

        env.anomalyThresholdUT = Float(s.magAnomalyThresholdUT)
        env.spikeThresholdKPa = Float(s.baroSpikeThresholdKPa)
        env.microSensitivityPa = s.microSensitivityPa
        env.setMagnetometerEnabled(s.magnetometerEnabled)
        env.setBarometerEnabled(s.barometerEnabled)

        AppAudio.setMuted(!s.soundEnabled)

        if rf.enabled != s.rfHeatmapEnabled { rf.enabled = s.rfHeatmapEnabled }
        rf.spacingMeters = s.rfCloudSpacingMeters

        fusion.lidarWeight = Float(s.fusionLidarWeight)
        fusion.agreementWindowM = Float(s.fusionAgreementWindowM)
    }

    func start() {
        guard !started else { return }
        applySettings()
        started = true
        ar.start()
        uwb.attach(arSession: ar.arView.session)
        ble.start()
        triggerHaptic.prepare()
        if settings.uwbEnabled || settings.beFoundEnabled { uwb.start() }
        uwb.setBeFound(settings.beFoundEnabled)
        if settings.beaconTxEnabled { beacon.start() }
        if settings.sonarEnabled { sonar.start() }
        env.start()
    }

    func sendPing() {
        beacon.ping()
    }

    func allTargets() -> [SensorTarget] {
        var list = uwb.targets()
        if bleOn { list += ble.targets().filter { isTargetVisible($0) } }
        if !uwbOn { list.removeAll { $0.isUWB } }
        return list
    }

    /// Phone-finder HUD / radar: UWB locks, the locked device, and the top 1–3 isolated phones.
    /// Stationary gadgets stay muted here and remain available as Tripwire anchors.
    /// ALL spam mode bypasses that filter and returns every live BLE ping.
    func hudTargets() -> [SensorTarget] {
        var list = uwb.targets()
        if !uwbOn { list.removeAll { $0.isUWB } }
        guard bleOn else { return list }
        if settings.bleSpamAll {
            for target in ble.targets() {
                if let id = target.bleID, ignoredDeviceIDs.contains(id), id != lockedDeviceID { continue }
                list.append(spamTarget(target))
            }
            return list
        }
        var allowed = Set(ble.phoneFinderDevices(limit: 3).map(\.id))
        if let lockedDeviceID { allowed.insert(lockedDeviceID) }
        for target in ble.targets() {
            if let id = target.bleID, ignoredDeviceIDs.contains(id), id != lockedDeviceID { continue }
            if let id = target.bleID, allowed.contains(id) {
                list.append(target)
            }
        }
        return list
    }

    /// Attach a live estimated world position so ALL mode can draw every ping immediately.
    private func spamTarget(_ target: SensorTarget) -> SensorTarget {
        var updated = target
        if updated.worldPosition == nil, let id = updated.bleID,
           let device = ble.devices.first(where: { $0.id == id }),
           let estimated = ble.estimatedWorldPosition(for: device) {
            updated.worldPosition = estimated
        }
        if updated.worldPosition == nil {
            updated.worldPosition = ar.worldPosition(for: updated)
        }
        if updated.worldPosition != nil {
            updated.isMapped = true
        }
        return updated
    }

    func toggleBLESpam() {
        settings.bleSpamAll.toggle()
        refreshOverlays()
    }

    func phoneFinderDevices() -> [BLEScannerManager.Device] {
        ble.phoneFinderDevices(limit: 3).filter { device in
            device.id == lockedDeviceID || !ignoredDeviceIDs.contains(device.id)
        }
    }

    func visibleBLEDevices() -> [BLEScannerManager.Device] {
        ble.visibleDevices().filter { device in
            if device.id == lockedDeviceID { return true }
            if ignoredDeviceIDs.contains(device.id) { return false }
            return settings.isCategoryVisible(device.category)
        }
        .sorted { $0.smoothedRSSI > $1.smoothedRSSI }
    }

    func analyzedCategoryCounts() -> [(DeviceCategory, Int)] {
        let visible = visibleBLEDevices()
        return DeviceCategory.allCases.map { category in
            (category, visible.filter { $0.category == category }.count)
        }
    }

    func isTargetVisible(_ target: SensorTarget) -> Bool {
        if target.isUWB { return true }
        if let id = target.bleID, id == lockedDeviceID { return true }
        if let id = target.bleID, ignoredDeviceIDs.contains(id) { return false }
        return settings.isCategoryVisible(target.category)
    }

    func ignoreDevice(_ id: UUID) {
        ignoredDeviceIDs.insert(id)
        persistIgnoredIDs()
        if lockedDeviceID == id { lockDevice(nil) }
    }

    func resetIgnoredDevices() {
        ignoredDeviceIDs.removeAll()
        persistIgnoredIDs()
    }

    private static func loadIgnoredIDs() -> Set<UUID> {
        let raw = UserDefaults.standard.stringArray(forKey: "roompulse.ignoredBLE") ?? []
        return Set(raw.compactMap(UUID.init(uuidString:)))
    }

    private func persistIgnoredIDs() {
        UserDefaults.standard.set(ignoredDeviceIDs.map(\.uuidString), forKey: "roompulse.ignoredBLE")
    }

    /// Called by the HUD refresh timer (~15 Hz) to recompute projected reticles and radar blips.
    func lockTarget(_ id: String?) {
        lockedTargetID = id
        if let id, id.hasPrefix("ble-"), let uuid = UUID(uuidString: String(id.dropFirst(4))) {
            lockedDeviceID = uuid
        } else if id == nil {
            lockedDeviceID = nil
        }
        ble.focusedDeviceID = lockedDeviceID
        ble.rememberLockFingerprint(for: lockedDeviceID)
        lastLockedRSSI = nil
        lockTrendCloser = nil
    }

    func lockDevice(_ id: UUID?) {
        lockedDeviceID = id
        lockedTargetID = id.map { "ble-" + $0.uuidString }
        ble.focusedDeviceID = id
        ble.rememberLockFingerprint(for: id)
        lastLockedRSSI = nil
        lockTrendCloser = nil
    }

    func armTapNearLock() {
        ble.armTapNearLock()
        objectWillChange.send()
    }

    func cancelTapNearLock() {
        ble.cancelTapNearLock()
        objectWillChange.send()
    }

    func rescanBLE() {
        lockDevice(nil)
        ble.rescan()
        ar.syncBLEMarkers([])
        finder.clear()
        ar.clearPixelFog()
        objectWillChange.send()
    }

    func setPulseScannerOpen(_ open: Bool) {
        pulseScannerOpen = open
        ar.barometerKeepsMesh = settings.barometerEnabled || open
        ar.movementDetectionEnabled = open
        if open {
            ar.relockMovementBaseline()
        }
        objectWillChange.send()
    }

    func relockMovementBaseline() {
        ar.relockMovementBaseline()
        objectWillChange.send()
    }

    func toggleDeviceLock(_ id: UUID) {
        if lockedDeviceID == id {
            lockDevice(nil)
        } else {
            lockDevice(id)
        }
    }

    func toggleSound() {
        settings.soundEnabled.toggle()
        AppAudio.setMuted(!settings.soundEnabled)
        if !settings.soundEnabled { lastProximityPingAt = .distantPast }
        objectWillChange.send()
    }

    func togglePingSound() {
        toggleSound()
    }

    func refreshOverlays() {
        if bleOn {
            ble.refineWorldPositions()
            ble.tickLiveSignals()
            if let tapID = ble.tickTapNearLock() {
                lockDevice(tapID)
            }
        }
        ar.tickMovementGhosts()
        tickPhoneFinder()
        let ts = hudTargets()
        targets = ts
        let cam = ar.cameraTransform
        var newReticles: [ReticleItem] = []
        var newBlips: [RadarBlip] = []
        var bleMarkers: [BLEMarkerSnapshot] = []
        let viewBounds = ar.arView.bounds
        // ARView can still be .zero on the first timer ticks after launch.
        guard viewBounds.width.isFinite, viewBounds.height.isFinite,
              viewBounds.width > 1, viewBounds.height > 1 else {
            reticles = []
            blips = []
            ar.syncBLEMarkers([])
            wallArrowAngle = nil
            handleRound2Events()
            refreshMotionRadar()
            return
        }
        let center = CGPoint(x: viewBounds.midX, y: viewBounds.midY)
        lockedWalkHint = nil

        if let lockedDeviceID {
            if let rematched = ble.rematchLockedDevice(lockedDeviceID), rematched != lockedDeviceID {
                lockDevice(rematched)
            } else if !ble.devices.contains(where: { $0.id == lockedDeviceID }) {
                lockDevice(nil)
            }
        }

        var visibleAR: [SensorTarget] = []
        for t in ts {
            if t.isUWB {
                visibleAR.append(t)
                continue
            }
            if let lockedDeviceID, t.id == "ble-" + lockedDeviceID.uuidString, !t.isMapped {
                lockedWalkHint = String(format: "Walk 4–6 ft · high-confidence lock %@ · %.1fm", t.label, t.distance)
            }
            if settings.bleSpamAll {
                // Raw BLE spam: every live ping with a world estimate renders immediately.
                if t.worldPosition != nil || ar.worldPosition(for: t) != nil {
                    visibleAR.append(t)
                }
            } else if t.isMapped, t.worldPosition != nil {
                // CLEAN: 3D boxes spawn only after a static, high-confidence triangulation lock.
                visibleAR.append(t)
            }
        }

        updateLockTrend()

        var aimedID: String? = nil
        var aimedScore = Double.greatestFiniteMagnitude
        for t in visibleAR {
            guard let world = t.worldPosition ?? ar.worldPosition(for: t),
                  world.x.isFinite, world.y.isFinite, world.z.isFinite,
                  let proj = ar.project(world), !proj.behind,
                  proj.point.x.isFinite, proj.point.y.isFinite else { continue }
            let dx = Double(proj.point.x - center.x)
            let dy = Double(proj.point.y - center.y)
            let score = hypot(dx, dy)
            if score.isFinite && score < 78 && score < aimedScore {
                aimedScore = score
                aimedID = t.id
            }
        }

        let compactIDs = Set(visibleAR.filter { !$0.isUWB }.sorted { ($0.rssi ?? -120) > ($1.rssi ?? -120) }.prefix(3).map { $0.id })

        for t in ts {
            var bearing: Float? = nil
            if let p = t.worldPosition, p.x.isFinite, p.y.isFinite, p.z.isFinite {
                bearing = SensorMath.relativeBearing(to: p, camera: cam)
            } else if let dir = t.relativeDirection, dir.x.isFinite, dir.z.isFinite {
                bearing = atan2(dir.x, -dir.z)
            } else if let yaw = t.worldYaw, yaw.isFinite {
                bearing = SensorMath.wrapAngle(yaw - SensorMath.cameraYaw(cam))
            }
            if let b = bearing, b.isFinite {
                newBlips.append(RadarBlip(id: t.id, kind: t.kind, distance: t.distance, bearing: b, isPhoneDevice: t.isPhoneDevice || t.kind == .friend, isLocked: lockedTargetID == t.id, isTriggered: t.isTriggered, triggerLevel: t.triggerLevel))
            }
        }

        for t in visibleAR {
            let world: SIMD3<Float>?
            if t.isUWB || settings.bleSpamAll {
                world = t.worldPosition ?? ar.worldPosition(for: t)
            } else {
                world = t.worldPosition
            }
            guard let world,
                  world.x.isFinite, world.y.isFinite, world.z.isFinite,
                  let proj = ar.project(world),
                  proj.point.x.isFinite, proj.point.y.isFinite else { continue }
            var pt = proj.point
            let maxX = viewBounds.width - 40
            let maxY = viewBounds.height - 160
            if maxX >= 40 {
                pt.x = min(max(pt.x, 40), maxX)
            }
            if maxY >= 120 {
                pt.y = min(max(pt.y, 120), maxY)
            }
            let locked = lockedTargetID == t.id
            let aimed = aimedID == t.id
            let highlighted = aimed || locked
            if t.kind != .uwb {
                bleMarkers.append(BLEMarkerSnapshot(id: t.id, position: world, kind: t.kind, highlighted: highlighted || t.isTriggered, isPhoneDevice: t.isPhoneDevice || t.kind == .friend, isLocked: locked, category: t.category, isTriggered: t.isTriggered, triggerLevel: t.triggerLevel))
            }
            let showsFull = highlighted || t.isTriggered
            let showsCompact = !showsFull && (settings.bleSpamAll || compactIDs.contains(t.id))
            var text = t.label
            if showsFull {
                text += " · " + String(format: "%.2fm", t.distance)
                if let rssi = t.rssi { text += String(format: " · %.0f dBm", rssi) }
                if locked { text = "LOCK · " + text }
                if t.isTriggered { text += String(format: " · Δ%+.1f", t.rssiDelta) }
            } else if showsCompact {
                text += " · " + String(format: "%.1fm", t.distance)
            }
            if proj.behind { text += " ◂ BEHIND" }
            newReticles.append(ReticleItem(id: t.id, kind: t.kind, text: text, point: pt, behind: proj.behind, distance: t.distance, highlighted: highlighted || t.isTriggered, rssi: t.rssi, isPhoneDevice: t.isPhoneDevice || t.kind == .friend, showsLabel: showsFull || showsCompact || t.isUWB || t.isTriggered, compactLabel: showsCompact && !t.isTriggered, isLocked: locked, isTriggered: t.isTriggered, triggerLevel: t.triggerLevel))
        }

        newReticles = Self.deoverlapLabels(newReticles)
        ar.syncBLEMarkers(bleOn ? bleMarkers : [])
        reticles = newReticles
        blips = newBlips
        updateWallArrow(reticles: newReticles, center: center, aimedID: aimedID)
        tickProximityPing(aimedID: aimedID)
        handleRound2Events()
        refreshMotionRadar()
    }

    private func updateWallArrow(reticles: [ReticleItem], center: CGPoint, aimedID: String?) {
        let focus: ReticleItem?
        if let lockedTargetID {
            focus = reticles.first(where: { $0.id == lockedTargetID })
        } else if let aimedID {
            focus = reticles.first(where: { $0.id == aimedID })
        } else {
            focus = nil
        }
        guard let focus, focus.point.x.isFinite, focus.point.y.isFinite,
              center.x.isFinite, center.y.isFinite else {
            wallArrowAngle = nil
            return
        }
        let dx = Double(focus.point.x - center.x)
        let dy = Double(focus.point.y - center.y)
        let dist = hypot(dx, dy)
        guard dist.isFinite else {
            wallArrowAngle = nil
            return
        }
        if lockedTargetID == nil && dist < 22 {
            wallArrowAngle = nil
            return
        }
        wallArrowAngle = atan2(dy, dx)
        if lockedTargetID == nil {
            wallArrowCloser = nil
        } else {
            wallArrowCloser = lockTrendCloser
        }
    }

    private func updateLockTrend() {
        guard let lockedDeviceID,
              let device = ble.devices.first(where: { $0.id == lockedDeviceID }) else {
            lockTrendCloser = nil
            lastLockedRSSI = nil
            return
        }
        let rssi = device.smoothedRSSI
        guard rssi.isFinite else { return }
        if let prev = lastLockedRSSI, prev.isFinite {
            let delta = rssi - prev
            if delta > 0.7 {
                lockTrendCloser = true
            } else if delta < -0.7 {
                lockTrendCloser = false
            }
        }
        lastLockedRSSI = rssi
    }

    private func tickProximityPing(aimedID: String?) {
        guard soundEnabled, !AppAudio.muted, bleOn else { return }
        let target: SensorTarget?
        if let lockedDeviceID {
            target = targets.first(where: { $0.id == "ble-" + lockedDeviceID.uuidString })
        } else if let triggered = targets.filter({ $0.isTriggered && !$0.isUWB }).max(by: { abs($0.rssiDelta) < abs($1.rssiDelta) }) {
            target = triggered
        } else {
            return
        }
        guard let target, let rssi = target.rssi, rssi.isFinite else { return }
        let clamped = min(max(rssi, -85), -45)
        let proximity = (clamped - (-85)) / 40
        let interval = TimeInterval(1.2 - proximity * (1.2 - 0.16))
        guard interval.isFinite, interval > 0.05 else { return }
        let now = Date()
        guard now.timeIntervalSince(lastProximityPingAt) >= interval else { return }
        lastProximityPingAt = now
        BLEProximityPingSound.shared.ping(proximity: proximity, aimed: aimedID == target.id)
    }

    private static func deoverlapLabels(_ items: [ReticleItem]) -> [ReticleItem] {
        // `1..<count` traps when count is 0 (`1..<0` is an invalid Range). At launch,
        // mapped BLE devices are empty, so the overlay list is often empty on the first ticks.
        let finiteItems = items.filter { $0.point.x.isFinite && $0.point.y.isFinite }
        guard finiteItems.count > 1 else { return finiteItems }
        var labeled = finiteItems.filter { $0.showsLabel }.sorted { lhs, rhs in
            if lhs.point.y == rhs.point.y { return lhs.point.x < rhs.point.x }
            return lhs.point.y < rhs.point.y
        }
        let unlabeled = finiteItems.filter { !$0.showsLabel }
        guard labeled.count > 1 else { return labeled + unlabeled }
        for i in 1..<labeled.count {
            let prev = labeled[i - 1]
            var current = labeled[i]
            let minGap: CGFloat = current.compactLabel ? 22 : 34
            guard prev.point.x.isFinite, prev.point.y.isFinite,
                  current.point.x.isFinite, current.point.y.isFinite else { continue }
            if abs(current.point.x - prev.point.x) < 120 && current.point.y - prev.point.y < minGap {
                let shiftedY = prev.point.y + minGap
                guard shiftedY.isFinite else { continue }
                current = ReticleItem(id: current.id, kind: current.kind, text: current.text,
                                      point: CGPoint(x: current.point.x, y: shiftedY),
                                      behind: current.behind, distance: current.distance,
                                      highlighted: current.highlighted, rssi: current.rssi,
                                      isPhoneDevice: current.isPhoneDevice, showsLabel: current.showsLabel,
                                      compactLabel: current.compactLabel, isLocked: current.isLocked,
                                      isTriggered: current.isTriggered, triggerLevel: current.triggerLevel)
                labeled[i] = current
            }
        }
        return labeled + unlabeled
    }

    private func handleRound2Events() {
        // Incoming friend ping
        if ble.friendPingFlashTrigger != lastSeenPingTrigger {
            lastSeenPingTrigger = ble.friendPingFlashTrigger
            friendPingName = ble.lastFriendPingName
            friendPingFlashID += 1
            friendPingVisible = true
            if soundEnabled { FriendPingSound.shared.chime() }
            let id = friendPingFlashID
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) { [weak self] in
                guard let self = self, self.friendPingFlashID == id else { return }
                self.friendPingVisible = false
            }
        }
        // Magnetic anomaly auto markers
        if env.anomalyEventCount != lastSeenAnomalyCount {
            lastSeenAnomalyCount = env.anomalyEventCount
            if autoMagMarkers {
                ar.dropMagneticMarker(automatic: true)
            }
        }
        // Honest barometer: pressure spikes / micro-pulses stay on the Pa waveform.
        // Never drop crosshair cyan pins or camera-center after-image spheres.
        if env.microPulseEventCount != lastSeenMicroPulseCount {
            lastSeenMicroPulseCount = env.microPulseEventCount
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        }
        if ble.triggerEventCount != lastSeenTriggerEventCount {
            lastSeenTriggerEventCount = ble.triggerEventCount
            fireTriggerHaptic()
        }
        // Round 3: RF heatmap intensity + distance-gated cloud placement.
        rf.updateIntensity(devices: bleOn ? ble.devices : [], scanning: bleOn && ble.enabled)
        rf.tick(cameraTransform: ar.cameraTransform, trackingNormal: ar.trackingText == "Tracking")
        // Fusion update
        fusion.update(lidarRange: ar.centerWallDistance,
                      sonarRange: sonarOn ? sonar.estimatedDistanceMeters : nil,
                      uwbTargets: uwbOn ? uwb.targets() : [],
                      bleTargets: bleOn ? ble.targets().filter { isTargetVisible($0) } : [],
                      bleTransmitting: beacon.broadcasting,
                      magnetometerActive: env.magnetometerAvailable && env.magnetometerEnabled,
                      barometerActive: env.barometerAvailable && env.barometerEnabled,
                      uwbActive: uwbOn && !uwb.locks.isEmpty,
                      bleScanning: bleOn,
                      rfMapActive: rf.enabled,
                      rfIntensityPercent: rf.intensityPercent,
                      rfCloudCount: ar.rfCloudCount)
        // Republish so nested manager state refreshes the HUD.
        fusionTick += 1
        objectWillChange.send()
    }

    func selectFinderUWB(_ peerID: String) {
        finder.select(.uwb(peerID))
        lockedTargetID = "uwb-" + peerID
        objectWillChange.send()
    }

    func selectFinderBLE(_ id: UUID) {
        lockDevice(id)
        finder.select(.ble(id))
        objectWillChange.send()
    }

    func pingLostPhone() {
        finder.ping(uwb: uwb)
        sendPing()
        objectWillChange.send()
    }

    func finderCandidates() -> [BLEScannerManager.Device] {
        ble.finderCandidatePhones(limit: 12).filter { device in
            device.id == lockedDeviceID || !ignoredDeviceIDs.contains(device.id)
        }
    }

    /// Phone Finder estimate + pixel fog. Does not change BLE marker lock rules.
    private func tickPhoneFinder() {
        finder.tick(ble: ble,
                    uwb: uwb,
                    roomPoints: ar.scannedRoomSamplePoints(),
                    camera: ar.cameraTransform,
                    pathLossExponent: Float(settings.blePathLossExponent))
        if let estimate = finder.estimate {
            ar.updatePixelFog(position: estimate.worldPosition,
                              uncertainty: estimate.uncertaintyMeters,
                              density: settings.fogDensity,
                              hue: settings.fogHue,
                              uwbLocked: estimate.uwbLocked)
        } else {
            ar.clearPixelFog()
        }
    }

    private func fireTriggerHaptic() {
        let now = Date()
        guard now.timeIntervalSince(lastHapticAt) >= 0.85 else { return }
        lastHapticAt = now
        triggerHaptic.impactOccurred(intensity: 1.0)
        triggerHaptic.prepare()
    }

    /// BARO HB radar: real LiDAR depth-diff movement only. Footer is live barometer Pa.
    private func refreshMotionRadar() {
        let cam = ar.cameraTransform
        var blips: [RadarBlip] = []
        for contact in ar.liveMovementContacts() {
            guard contact.distance.isFinite, contact.position.x.isFinite else { continue }
            let bearing = SensorMath.relativeBearing(to: contact.position, camera: cam)
            guard bearing.isFinite else { continue }
            blips.append(RadarBlip(id: contact.id,
                                   kind: .ble,
                                   distance: contact.distance,
                                   bearing: bearing,
                                   isPhoneDevice: false,
                                   isLocked: false,
                                   isTriggered: true,
                                   triggerLevel: min(max(contact.intensity, 0), 1)))
        }
        motionBlips = blips.sorted { $0.distance < $1.distance }
        let pressurePulse = settings.barometerEnabled && (env.microPulseActive || env.pressureSpike)
        motionRadarTriggered = pressurePulse || !motionBlips.isEmpty
        if settings.barometerEnabled {
            motionRadarFooter = String(format: "%+.1fPa", env.microDeltaPa)
        } else if let nearest = motionBlips.map(\.distance).filter({ $0.isFinite }).min() {
            motionRadarFooter = String(format: "%.1fm", nearest)
        } else {
            motionRadarFooter = "--.-m"
        }
    }
}


struct ContentView: View {
    @StateObject private var model = AppModel()
    @State private var heartbeatExpanded = false
    @State private var showCallsignEditor = false
    @State private var callsignDraft = ""
    @State private var showModMenu = false
    @State private var hudVisible = true
    @State private var showDevices = false
    @State private var showLockPicker = false
    @State private var fusionOpen = false
    @State private var telemetryOpen = false
    @State private var radarOpen = false
    @State private var toolsOpen = false
    @State private var tripwireOpen = false
    @State private var phonesOpen = false
    @State private var finderOpen = false
    @State private var baroRadarOpen = false
    @State private var motionHeartbeatExpanded = false
    private let refresh = Timer.publish(every: 1.0 / 15.0, on: .main, in: .common).autoconnect()
    private let tabSpring = Animation.spring(response: 0.32, dampingFraction: 0.82)

    var body: some View {
        ZStack {
            ARViewport(manager: model.ar)
                .ignoresSafeArea()

            AimCrosshair(arrowAngle: model.wallArrowAngle, closer: model.wallArrowCloser)
                .allowsHitTesting(false)

            // Through-wall reticles overlay (drawn above AR so labels stay readable through walls)
            ForEach(model.reticles) { r in
                DeviceLabelView(item: r)
                    .position(r.point)
                    .allowsHitTesting(false)
            }

            if model.friendPingVisible {
                FriendPingFlashView(name: model.friendPingName)
                    .id(model.friendPingFlashID)
                    .ignoresSafeArea()
            }

            if model.finder.beFoundVisible {
                PhoneFinderFlashView()
                    .id(model.finder.beFoundFlashID)
                    .ignoresSafeArea()
            }

            PhoneFinderHUDOverlay(
                estimate: model.finder.estimate,
                projected: finderProjectedPoint()?.point,
                behind: finderProjectedPoint()?.behind ?? false,
                viewSize: model.ar.arView.bounds.size
            )
            .ignoresSafeArea()

            VStack(spacing: 8) {
                topBar
                bleSpamToggle
                if model.lockedDeviceID != nil {
                    lockedTargetPill
                }
                if let hint = model.lockedWalkHint {
                    Text(hint)
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .foregroundColor(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(.ultraThinMaterial)
                        .clipShape(Capsule())
                        .overlay(Capsule().stroke(Color.red.opacity(0.8), lineWidth: 1))
                }
                if hudVisible {
                    collapsibleHUD
                } else {
                    Spacer(minLength: 0)
                }
            }
            .padding(.horizontal, 10)
            .padding(.top, 8)
            .padding(.bottom, 10)

            if showModMenu {
                Color.black.opacity(0.35)
                    .ignoresSafeArea()
                    .onTapGesture { withAnimation(.easeInOut(duration: 0.25)) { showModMenu = false } }
                    .transition(.opacity)
                GeometryReader { geo in
                    HStack(spacing: 0) {
                        Spacer(minLength: 0)
                        ModMenuView(settings: model.settings) {
                            withAnimation(.easeInOut(duration: 0.25)) { showModMenu = false }
                        }
                        .frame(width: min(geo.size.width * 0.88, 380))
                    }
                }
                .transition(.move(edge: .trailing))
            }
        }
        .onAppear { model.start() }
        .onReceive(refresh) { _ in model.refreshOverlays() }
        .alert("Your RoomPulse Callsign", isPresented: $showCallsignEditor) {
            TextField("DREW", text: $callsignDraft)
                .textInputAutocapitalization(.characters)
            Button("Save") {
                let clean = BLEBeaconManager.sanitize(callsignDraft)
                if !clean.isEmpty { model.beacon.callsign = clean }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Up to 8 letters or numbers. Friends see it as RP:CALLSIGN.")
        }
        .onChange(of: showCallsignEditor) { _, showing in
            if showing { callsignDraft = model.beacon.callsign }
        }
        .sheet(isPresented: $showDevices) {
            BLEDevicesView(
                devices: model.visibleBLEDevices(),
                nameFor: { model.ble.displayName(for: $0) },
                lockedID: model.lockedTargetID,
                ignoredCount: model.ignoredDeviceIDs.count,
                logText: { model.ble.bleLogText() },
                settings: model.settings,
                onSelect: { device in
                    model.toggleDeviceLock(device.id)
                },
                onIgnore: { device in
                    model.ignoreDevice(device.id)
                },
                onRetag: { device, category in
                    model.ble.setCategoryOverride(device.id, category: category)
                    model.objectWillChange.send()
                },
                onResetIgnored: { model.resetIgnoredDevices() },
                onUnlock: { model.lockDevice(nil) },
                onClose: { showDevices = false }
            )
        }
        .sheet(isPresented: $showLockPicker) {
            BLELockTargetView(
                devices: lockPickerDevices(),
                nameFor: { model.ble.displayName(for: $0) },
                lockedID: model.lockedDeviceID,
                onLock: { device in
                    model.lockDevice(device.id)
                    showLockPicker = false
                },
                onUnlock: {
                    model.lockDevice(nil)
                    showLockPicker = false
                },
                onClose: { showLockPicker = false }
            )
        }
    }

    private var collapsibleHUD: some View {
        VStack(spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 8) {
                    HUDTabPill(title: "FUSION", expanded: fusionOpen) {
                        withAnimation(tabSpring) { fusionOpen.toggle() }
                    }
                    if fusionOpen {
                        FusionBarView(model: model, showCallsignEditor: $showCallsignEditor)
                            .transition(.move(edge: .top).combined(with: .opacity))
                    }
                    HUDTabPill(title: "TOOLS", expanded: toolsOpen) {
                        withAnimation(tabSpring) { toolsOpen.toggle() }
                    }
                    if toolsOpen {
                        toolsPanel
                            .transition(.move(edge: .top).combined(with: .opacity))
                    }
                    HUDTabPill(title: "TRIPWIRE", expanded: tripwireOpen) {
                        withAnimation(tabSpring) { tripwireOpen.toggle() }
                    }
                    if tripwireOpen {
                        liveBLEStatusStrip
                            .transition(.move(edge: .top).combined(with: .opacity))
                        tripwirePanel
                            .transition(.move(edge: .top).combined(with: .opacity))
                    }
                    HUDTabPill(title: "PHONES", expanded: phonesOpen) {
                        withAnimation(tabSpring) { phonesOpen.toggle() }
                    }
                    if phonesOpen {
                        phoneFinderPanel
                            .transition(.move(edge: .top).combined(with: .opacity))
                    }
                    HUDTabPill(title: "PHONE FINDER", expanded: finderOpen) {
                        withAnimation(tabSpring) { finderOpen.toggle() }
                    }
                    if finderOpen {
                        phoneFinderBuild8Panel
                            .transition(.move(edge: .top).combined(with: .opacity))
                    }
                }
                .frame(maxWidth: 360, alignment: .leading)
                Spacer(minLength: 0)
            }

            Spacer(minLength: 0)

            HStack(alignment: .bottom, spacing: 8) {
                VStack(alignment: .leading, spacing: 8) {
                    if radarOpen {
                        HeartbeatSensorView(blips: model.blips, soundEnabled: model.soundEnabled, expanded: $heartbeatExpanded,
                                            maxRangeMeters: model.settings.radarMaxRangeM,
                                            sweepSpeed: model.settings.radarSweepSpeed)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                    HUDTabPill(title: "RADAR", expanded: radarOpen) {
                        withAnimation(tabSpring) { radarOpen.toggle() }
                    }
                }
                VStack(alignment: .leading, spacing: 8) {
                    if baroRadarOpen {
                        HeartbeatSensorView(blips: model.motionBlips, soundEnabled: model.soundEnabled, expanded: $motionHeartbeatExpanded,
                                            maxRangeMeters: model.settings.radarMaxRangeM,
                                            sweepSpeed: model.settings.radarSweepSpeed,
                                            title: "BARO HB",
                                            style: .motion,
                                            triggered: model.motionRadarTriggered,
                                            footerText: model.motionRadarFooter)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                        baroHBPanel
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                    HUDTabPill(title: "BARO HB", expanded: baroRadarOpen) {
                        withAnimation(tabSpring) {
                            let next = !baroRadarOpen
                            baroRadarOpen = next
                            model.setPulseScannerOpen(next)
                        }
                    }
                }
                Spacer(minLength: 0)
                VStack(alignment: .trailing, spacing: 8) {
                    if telemetryOpen {
                        telemetryCard
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                    HUDTabPill(title: "TELEMETRY", expanded: telemetryOpen) {
                        withAnimation(tabSpring) { telemetryOpen.toggle() }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private var baroHBPanel: some View {
        let pulse = model.env.microPulseActive || model.env.pressureSpike
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("BARO")
                    .font(.system(size: 10, weight: .black, design: .monospaced))
                    .foregroundColor(pulse ? Color(red: 1.0, green: 0.13, blue: 0.20) : Color(red: 0.35, green: 0.92, blue: 1.0))
                Text(String(format: "%+.1f Pa", model.env.microDeltaPa))
                    .font(.system(size: 11, weight: .heavy, design: .monospaced))
                    .foregroundColor(.white)
                Spacer(minLength: 4)
                Text(pulse ? "DRAFT" : "LIVE")
                    .font(.system(size: 9, weight: .black, design: .monospaced))
                    .foregroundColor(pulse ? Color(red: 1.0, green: 0.35, blue: 0.85) : Color(red: 0.35, green: 0.92, blue: 1.0))
            }
            BaroMovementMonitorView(samples: model.env.microHistoryPa, pulse: pulse)
                .frame(width: 150, height: 52)
            HStack(spacing: 6) {
                Text(model.ar.movementBaselineLocked ? "BASE LOCK" : "LOCKING")
                    .font(.system(size: 9, weight: .black, design: .monospaced))
                    .foregroundColor(.white.opacity(0.75))
                Spacer(minLength: 4)
                Text("GHOST \(model.ar.movementGhostCount)")
                    .font(.system(size: 9, weight: .heavy, design: .monospaced))
                    .foregroundColor(.white.opacity(0.75))
            }
            Button {
                model.relockMovementBaseline()
            } label: {
                Text("Re-Lock Baseline")
                    .font(.system(size: 10, weight: .black, design: .monospaced))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 7)
                    .background(Color(red: 0.35, green: 0.92, blue: 1.0).opacity(0.9))
                    .foregroundColor(.black)
                    .clipShape(Capsule())
            }
            .buttonStyle(.plain)
        }
        .padding(8)
        .frame(width: 166, alignment: .leading)
        .background(Color.black.opacity(0.48))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke((pulse ? Color(red: 1.0, green: 0.13, blue: 0.20) : Color(red: 0.35, green: 0.92, blue: 1.0)).opacity(0.7), lineWidth: 1.1)
        )
    }

    private var toolsPanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("TOOLS")
                .font(.system(size: 10, weight: .black, design: .monospaced))
                .foregroundColor(Color(red: 0.2, green: 1.0, blue: 0.9))
            CategoryFilterBar(settings: model.settings)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ToggleChip(title: "LiDAR Mesh", isOn: model.settings.lidarMeshEnabled) {
                        model.settings.lidarMeshEnabled.toggle()
                    }
                    ToggleChip(title: "BLE Scan", isOn: model.settings.bleScanEnabled) {
                        model.settings.bleScanEnabled.toggle()
                    }
                    ToggleChip(title: model.settings.bleSpamTitle, isOn: model.settings.bleSpamAll) {
                        model.toggleBLESpam()
                    }
                    ToggleChip(title: model.soundEnabled ? "Sound ON" : "Sound Muted", isOn: model.soundEnabled) {
                        model.toggleSound()
                    }
                    ToggleChip(title: model.settings.bleFilter.chipTitle, isOn: model.settings.bleFilter != .all) {
                        model.settings.bleFilter = model.settings.bleFilter.next()
                    }
                    ToggleChip(title: "UWB Lock", isOn: model.settings.uwbEnabled) {
                        model.settings.uwbEnabled.toggle()
                    }
                    ToggleChip(title: "Sonar", isOn: model.settings.sonarEnabled) {
                        model.settings.sonarEnabled.toggle()
                    }
                    ToggleChip(title: "RF Map", isOn: model.settings.rfHeatmapEnabled) {
                        model.settings.rfHeatmapEnabled.toggle()
                    }
                    ToggleChip(title: model.beacon.broadcasting ? "Beacon TX: ON" : "Beacon TX: OFF", isOn: model.settings.beaconTxEnabled) {
                        model.settings.beaconTxEnabled.toggle()
                    }
                    ToggleChip(title: model.autoMagMarkers ? "Auto MAG Mark" : "Manual MAG Mark", isOn: model.settings.autoPinMagMarkers) {
                        model.settings.autoPinMagMarkers.toggle()
                    }
                    ToggleChip(title: "Zero Baro", isOn: false) {
                        model.env.rezeroMicroBaro()
                        model.objectWillChange.send()
                    }
                    ToggleChip(title: "PIN MAG (\(model.ar.markerCount))", isOn: false) {
                        model.ar.dropMagneticMarker(automatic: false)
                    }
                    ToggleChip(title: "PIN G (\(model.ar.gMarkerCount))", isOn: false) {
                        model.ar.dropGravityMarker(automatic: false)
                    }
                    ToggleChip(title: "Undo Pin", isOn: false) {
                        guard model.ar.pinCount > 0 else { return }
                        _ = model.ar.undoLastPin()
                        model.objectWillChange.send()
                    }
                    ToggleChip(title: "Clear Pins", isOn: false) {
                        guard model.ar.pinCount > 0 else { return }
                        model.ar.clearMarkers()
                        model.objectWillChange.send()
                    }
                    ToggleChip(title: "Clear (\(model.ar.orbCount + model.ar.markerCount + model.ar.rfCloudCount))", isOn: false) {
                        model.ar.clearOrbs()
                        model.rf.clearClouds()
                        model.ar.clearMovementGhosts()
                        model.ar.clearPixelFog()
                        model.rescanBLE()
                    }
                }
            }
        }
        .padding(10)
        .background(.ultraThinMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.white.opacity(0.22), lineWidth: 1))
    }

    private var hudToggleButton: some View {
        Button {
            withAnimation(tabSpring) { hudVisible.toggle() }
        } label: {
            Text(hudVisible ? "HIDE HUD" : "SHOW HUD")
                .font(.system(size: 11, weight: .black, design: .monospaced))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .padding(.horizontal, 8)
                .padding(.vertical, 8)
                .background(.ultraThinMaterial)
                .foregroundColor(.white)
                .clipShape(Capsule())
                .overlay(Capsule().stroke(Color.white.opacity(0.35), lineWidth: 1))
        }
        .buttonStyle(.plain)
    }

    private var devicesButton: some View {
        Button {
            showDevices = true
        } label: {
            Text("DEVICES")
                .font(.system(size: 11, weight: .black, design: .monospaced))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .padding(.horizontal, 8)
                .padding(.vertical, 7)
                .background(Color(red: 0.2, green: 1.0, blue: 0.9).opacity(0.9))
                .foregroundColor(.black)
                .clipShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private var bleSpamToggle: some View {
        Button {
            model.toggleBLESpam()
        } label: {
            Text(model.settings.bleSpamTitle)
                .font(.system(size: 13, weight: .black, design: .monospaced))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .padding(.horizontal, 18)
                .padding(.vertical, 10)
                .frame(minHeight: 42)
                .background(model.settings.bleSpamAll ? Color(red: 1.0, green: 0.55, blue: 0.12).opacity(0.95) : Color(red: 0.2, green: 1.0, blue: 0.9).opacity(0.92))
                .foregroundColor(.black)
                .clipShape(Capsule())
                .overlay(Capsule().stroke(Color.white.opacity(0.45), lineWidth: 1.2))
                .shadow(color: (model.settings.bleSpamAll ? Color.orange : Color.cyan).opacity(0.55), radius: 8, y: 2)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(model.settings.bleSpamAll ? "BLE all devices on" : "BLE clean filtered view")
    }

    // MARK: - Top bar

    /// Round 4: prominent MODS button pinned to the top-right of the HUD.
    private var modsButton: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.25)) { showModMenu.toggle() }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "slider.horizontal.3")
                Text("MODS")
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
            .font(.system(size: 12, weight: .black, design: .monospaced))
            .padding(.horizontal, 8)
            .padding(.vertical, 8)
            .background(Color(red: 1.0, green: 0.55, blue: 0.1))
            .foregroundColor(.black)
            .clipShape(Capsule())
            .shadow(color: Color.orange.opacity(0.8), radius: 6)
        }
        .buttonStyle(.plain)
    }

    private var viewModeButton: some View {
        Button {
            model.settings.meshView = model.settings.meshView.next()
        } label: {
            Text(model.settings.meshView.chipTitle)
                .font(.system(size: 11, weight: .black, design: .monospaced))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .padding(.horizontal, 8)
                .padding(.vertical, 8)
                .background(.ultraThinMaterial)
                .foregroundColor(.white)
                .clipShape(Capsule())
                .overlay(Capsule().stroke(Color.white.opacity(0.3), lineWidth: 1))
        }
        .buttonStyle(.plain)
    }

    private var pingSoundButton: some View {
        Button {
            model.toggleSound()
        } label: {
            Image(systemName: model.soundEnabled ? "speaker.wave.2.fill" : "speaker.slash.fill")
                .font(.system(size: 12, weight: .black))
                .padding(.horizontal, 8)
                .padding(.vertical, 8)
                .background(model.soundEnabled ? Color(red: 1.0, green: 0.13, blue: 0.20).opacity(0.9) : Color.white.opacity(0.12))
                .foregroundColor(model.soundEnabled ? .white : .white.opacity(0.85))
                .clipShape(Capsule())
                .overlay(Capsule().stroke(Color.white.opacity(0.3), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(model.soundEnabled ? "Mute sound" : "Enable sound")
    }

    private var lockedTargetPill: some View {
        let device = model.lockedDeviceID.flatMap { id in model.ble.devices.first(where: { $0.id == id }) }
        let name = device.map { model.ble.displayName(for: $0) } ?? "TARGET"
        let rssi = device?.smoothedRSSI ?? -120
        let dist = device.map { BLEScannerManager.estimateDistance(rssi: $0.smoothedRSSI, txPower: $0.txPower, exponent: Float(model.settings.blePathLossExponent)) } ?? 0
        let heat = CGFloat(min(max((rssi + 90) / 50, 0), 1))
        let triggered = device?.isTriggered == true
        let delta = device?.rssiDelta ?? 0
        return HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(String(format: "LOCKED: %@ · %.0f dBm · Δ%+.1f · %.1fm", name, rssi, delta, dist))
                        .font(.system(size: 11, weight: .black, design: .monospaced))
                        .foregroundColor(triggered ? Color(red: 1.0, green: 0.13, blue: 0.20) : .white)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                    if let closer = model.lockTrendCloser {
                        Text(closer ? "▲ Closer" : "▼ Farther")
                            .font(.system(size: 10, weight: .black, design: .monospaced))
                            .foregroundColor(closer ? Color(red: 1.0, green: 0.35, blue: 0.25) : Color(red: 0.45, green: 0.75, blue: 1.0))
                            .lineLimit(1)
                    }
                }
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.15)).frame(height: 7)
                    Capsule()
                        .fill(LinearGradient(colors: [Color.blue, Color.yellow, Color(red: 1.0, green: 0.13, blue: 0.20)],
                                             startPoint: .leading, endPoint: .trailing))
                        .frame(width: max(8, 168 * heat), height: 7)
                }
                .frame(width: 168, height: 7)
            }
            Button {
                model.lockDevice(nil)
            } label: {
                Text("Unlock")
                    .font(.system(size: 11, weight: .black, design: .monospaced))
                    .lineLimit(1)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Color.white.opacity(0.16))
                    .foregroundColor(.white)
                    .clipShape(Capsule())
            }
            .buttonStyle(.plain)
            if let lockedDeviceID = model.lockedDeviceID {
                Button {
                    model.ignoreDevice(lockedDeviceID)
                } label: {
                    Image(systemName: "eye.slash")
                        .font(.system(size: 12, weight: .black))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Color.white.opacity(0.16))
                        .foregroundColor(.white)
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Ignore locked device")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial)
        .clipShape(Capsule())
        .overlay(Capsule().stroke(Color(red: 1.0, green: 0.13, blue: 0.20).opacity(0.85), lineWidth: 1.2))
    }

    private var liveBLEStatusStrip: some View {
        let scanning = model.bleOn && model.ble.bluetoothStateText == "Scanning"
        let triggered = model.ble.activeTriggerCount > 0
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Circle()
                    .fill(triggered ? Color(red: 1.0, green: 0.13, blue: 0.20) : (scanning ? Color(red: 0.2, green: 1.0, blue: 0.9) : Color.white.opacity(0.35)))
                    .frame(width: 7, height: 7)
                    .opacity(scanning || triggered ? 1 : 0.55)
                Text(triggered ? "TRIGGER" : (scanning ? "SCANNING" : model.ble.bluetoothStateText.uppercased()))
                    .font(.system(size: 10, weight: .black, design: .monospaced))
                    .foregroundColor(triggered ? Color(red: 1.0, green: 0.13, blue: 0.20) : .white)
                Text("\(model.ble.packetRate) pkt/s")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundColor(.white.opacity(0.7))
                Text(String(format: "Δ%+.1f", model.ble.livePeakDelta))
                    .font(.system(size: 10, weight: .heavy, design: .monospaced))
                    .foregroundColor(triggered ? Color(red: 1.0, green: 0.13, blue: 0.20) : Color(red: 0.2, green: 1.0, blue: 0.9))
                Spacer(minLength: 4)
                Button {
                    showLockPicker = true
                } label: {
                    Text(model.lockedDeviceID == nil ? "LOCK TARGET" : "LOCKED")
                        .font(.system(size: 10, weight: .black, design: .monospaced))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(model.lockedDeviceID == nil ? Color.white.opacity(0.14) : Color(red: 0.2, green: 1.0, blue: 0.9).opacity(0.9))
                        .foregroundColor(model.lockedDeviceID == nil ? .white : .black)
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
                Button {
                    model.settings.bleTripwireEnabled.toggle()
                } label: {
                    Text(model.settings.bleTripwireEnabled ? "TRIPWIRE ON" : "TRIPWIRE")
                        .font(.system(size: 10, weight: .black, design: .monospaced))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(model.settings.bleTripwireEnabled ? Color(red: 1.0, green: 0.55, blue: 0.1).opacity(0.9) : Color.white.opacity(0.14))
                        .foregroundColor(model.settings.bleTripwireEnabled ? .black : .white)
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
            }
            BLEDeltaPulseLine(samples: model.ble.deltaPulse,
                              threshold: Float(model.settings.bleTriggerThresholdDBm),
                              triggered: triggered)
                .frame(height: 36)
            HStack(spacing: 8) {
                Text("SENS")
                    .font(.system(size: 9, weight: .black, design: .monospaced))
                    .foregroundColor(.white.opacity(0.75))
                Slider(value: Binding(
                    get: { model.settings.bleTriggerThresholdDBm },
                    set: { model.settings.bleTriggerThresholdDBm = min(max($0, 2.0), 10.0) }
                ), in: 2.0...10.0)
                .tint(triggered ? Color(red: 1.0, green: 0.13, blue: 0.20) : Color(red: 0.2, green: 1.0, blue: 0.9))
                Text(String(format: "%.1f dBm", model.settings.bleTriggerThresholdDBm))
                    .font(.system(size: 9, weight: .heavy, design: .monospaced))
                    .foregroundColor(Color(red: 1.0, green: 0.8, blue: 0.3))
                    .frame(width: 58, alignment: .trailing)
            }
            if triggered, !model.ble.lastTriggerLabel.isEmpty {
                Text(String(format: "%@  Δ%+.1f dBm", model.ble.lastTriggerLabel, model.ble.lastTriggerDelta))
                    .font(.system(size: 10, weight: .black, design: .monospaced))
                    .foregroundColor(Color(red: 1.0, green: 0.13, blue: 0.20))
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke((triggered ? Color(red: 1.0, green: 0.13, blue: 0.20) : Color.white).opacity(triggered ? 0.85 : 0.18), lineWidth: triggered ? 1.4 : 1))
    }

    private func lockPickerDevices() -> [BLEScannerManager.Device] {
        let phones = model.phoneFinderDevices()
        if !phones.isEmpty { return phones }
        return model.ble.visibleDevices().filter { device in
            device.id == model.lockedDeviceID || !model.ignoredDeviceIDs.contains(device.id)
        }
    }

    private var phoneFinderPanel: some View {
        let phones = model.phoneFinderDevices()
        let focus = phones.first(where: { $0.id == model.lockedDeviceID }) ?? phones.first
        let rssi = focus?.smoothedRSSI ?? -120
        let heat = CGFloat(min(max((rssi + Float(90)) / Float(50), Float(0)), Float(1)))
        let heatLabel: String = {
            if rssi > -55 { return "HOT" }
            if rssi > -70 { return "WARM" }
            return "COLD"
        }()
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("PHONE FINDER")
                    .font(.system(size: 10, weight: .black, design: .monospaced))
                    .foregroundColor(Color(red: 1.0, green: 0.13, blue: 0.20))
                Text("top \(phones.count) · muted \(model.ble.stationaryMutedCount)")
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundColor(.white.opacity(0.7))
                Spacer(minLength: 4)
                Button {
                    if model.ble.tapNearLockArmed {
                        model.cancelTapNearLock()
                    } else {
                        model.armTapNearLock()
                    }
                } label: {
                    Text(model.ble.tapNearLockArmed ? "CANCEL NEAR" : "TAP-NEAR LOCK")
                        .font(.system(size: 10, weight: .black, design: .monospaced))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(model.ble.tapNearLockArmed ? Color(red: 1.0, green: 0.55, blue: 0.1).opacity(0.9) : Color.white.opacity(0.14))
                        .foregroundColor(model.ble.tapNearLockArmed ? .black : .white)
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
            }
            if phones.isEmpty {
                Text("Listening for Apple / Android phones… stationary gadgets muted")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(.white.opacity(0.7))
            } else {
                ForEach(phones) { device in
                    Button {
                        model.toggleDeviceLock(device.id)
                    } label: {
                        HStack {
                            Text(model.ble.displayName(for: device))
                                .font(.system(size: 11, weight: .bold, design: .monospaced))
                                .foregroundColor(Color(red: 1.0, green: 0.13, blue: 0.20))
                                .lineLimit(1)
                            Spacer()
                            Text(String(format: "%.0f dBm", device.smoothedRSSI))
                                .font(.system(size: 10, weight: .heavy, design: .monospaced))
                                .foregroundColor(.white)
                        }
                    }
                    .buttonStyle(.plain)
                }
                HStack(spacing: 8) {
                    Text(heatLabel)
                        .font(.system(size: 10, weight: .black, design: .monospaced))
                        .foregroundColor(heat > 0.66 ? Color(red: 1.0, green: 0.13, blue: 0.20) : (heat > 0.33 ? Color.yellow : Color(red: 0.45, green: 0.75, blue: 1.0)))
                        .frame(width: 42, alignment: .leading)
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.white.opacity(0.15)).frame(height: 8)
                        Capsule()
                            .fill(LinearGradient(colors: [Color.blue, Color.yellow, Color(red: 1.0, green: 0.13, blue: 0.20)],
                                                 startPoint: .leading, endPoint: .trailing))
                            .frame(width: max(8, 180 * heat), height: 8)
                    }
                    .frame(width: 180, height: 8)
                    Text("COLD ← → HOT")
                        .font(.system(size: 8, weight: .bold, design: .monospaced))
                        .foregroundColor(.white.opacity(0.55))
                }
            }
            if model.ble.tapNearLockArmed || !model.ble.tapNearLockStatus.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text(model.ble.tapNearLockStatus.isEmpty ? "Hold iPhone next to the target phone · > -50 dBm for 2s" : model.ble.tapNearLockStatus)
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundColor(Color(red: 1.0, green: 0.8, blue: 0.3))
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.white.opacity(0.12))
                            Capsule()
                                .fill(Color(red: 1.0, green: 0.55, blue: 0.1))
                                .frame(width: max(6, geo.size.width * CGFloat(model.ble.tapNearLockProgress)))
                        }
                    }
                    .frame(height: 6)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color(red: 1.0, green: 0.13, blue: 0.20).opacity(0.45), lineWidth: 1))
    }

    private var phoneFinderBuild8Panel: some View {
        let phones = model.finderCandidates()
        let gold = Color(red: 1.0, green: 0.82, blue: 0.18)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("PHONE FINDER")
                    .font(.system(size: 10, weight: .black, design: .monospaced))
                    .foregroundColor(gold)
                Text(model.finder.statusText)
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundColor(.white.opacity(0.75))
                    .lineLimit(1)
                Spacer(minLength: 4)
            }
            HStack(spacing: 8) {
                ToggleChip(title: model.settings.beFoundEnabled ? "Be Found: ON" : "Be Found", isOn: model.settings.beFoundEnabled) {
                    model.settings.beFoundEnabled.toggle()
                }
                Button {
                    model.pingLostPhone()
                } label: {
                    Text("PING")
                        .font(.system(size: 12, weight: .black, design: .monospaced))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                        .background(gold.opacity(0.95))
                        .foregroundColor(.black)
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
                if model.finder.selected != nil {
                    Button {
                        model.finder.clear()
                        model.ar.clearPixelFog()
                        model.objectWillChange.send()
                    } label: {
                        Text("Clear")
                            .font(.system(size: 10, weight: .black, design: .monospaced))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(Color.white.opacity(0.14))
                            .foregroundColor(.white)
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            if let estimate = model.finder.estimate {
                Text(String(format: "%@ · %.2fm · ±%.2fm · %@", estimate.source, estimate.distanceMeters, estimate.uncertaintyMeters, estimate.label))
                    .font(.system(size: 10, weight: .heavy, design: .monospaced))
                    .foregroundColor(.white)
                    .lineLimit(2)
            }
            Text("Same Wi-Fi · RoomPulse peers")
                .font(.system(size: 9, weight: .black, design: .monospaced))
                .foregroundColor(.white.opacity(0.65))
            if model.uwb.locks.isEmpty && model.uwb.connectedPeers.isEmpty {
                Text(model.uwb.statusText)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(.white.opacity(0.7))
            } else {
                ForEach(model.uwb.locks) { lock in
                    Button {
                        model.selectFinderUWB(lock.id)
                    } label: {
                        HStack {
                            Text(lock.peerName)
                                .font(.system(size: 11, weight: .bold, design: .monospaced))
                                .foregroundColor(gold)
                                .lineLimit(1)
                            Spacer()
                            Text(lock.distance.map { String(format: "%.2fm UWB", $0) } ?? "linking")
                                .font(.system(size: 10, weight: .heavy, design: .monospaced))
                                .foregroundColor(.white)
                        }
                    }
                    .buttonStyle(.plain)
                }
                ForEach(model.uwb.connectedPeers.filter { peer in
                    !model.uwb.locks.contains(where: { $0.id == peer || $0.peerName == peer })
                }, id: \.self) { peer in
                    Button {
                        model.selectFinderUWB(peer)
                    } label: {
                        HStack {
                            Text(peer)
                                .font(.system(size: 11, weight: .bold, design: .monospaced))
                                .foregroundColor(gold)
                                .lineLimit(1)
                            Spacer()
                            Text("linking")
                                .font(.system(size: 10, weight: .heavy, design: .monospaced))
                                .foregroundColor(.white)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            Text("BLE phones · walk to tighten the grid")
                .font(.system(size: 9, weight: .black, design: .monospaced))
                .foregroundColor(.white.opacity(0.65))
            if phones.isEmpty {
                Text("Listening for nearby phones…")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(.white.opacity(0.7))
            } else {
                ForEach(phones) { device in
                    Button {
                        model.selectFinderBLE(device.id)
                    } label: {
                        HStack {
                            Text(model.ble.displayName(for: device))
                                .font(.system(size: 11, weight: .bold, design: .monospaced))
                                .foregroundColor(Color(red: 1.0, green: 0.35, blue: 0.45))
                                .lineLimit(1)
                            Spacer()
                            Text(String(format: "%.0f dBm", device.smoothedRSSI))
                                .font(.system(size: 10, weight: .heavy, design: .monospaced))
                                .foregroundColor(.white)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            HStack(spacing: 8) {
                Text("DENS")
                    .font(.system(size: 9, weight: .black, design: .monospaced))
                    .foregroundColor(.white.opacity(0.75))
                Slider(value: Binding(
                    get: { Double(model.settings.fogDensity) },
                    set: { model.settings.fogDensity = Float(min(max($0, 0.12), 1.0)) }
                ), in: 0.12...1.0)
                .tint(gold)
                Text(String(format: "%.0f%%", model.settings.fogDensity * 100))
                    .font(.system(size: 9, weight: .heavy, design: .monospaced))
                    .foregroundColor(gold)
                    .frame(width: 36, alignment: .trailing)
            }
            HStack(spacing: 8) {
                Text("COLOR")
                    .font(.system(size: 9, weight: .black, design: .monospaced))
                    .foregroundColor(.white.opacity(0.75))
                Slider(value: Binding(
                    get: { Double(model.settings.fogHue) },
                    set: { model.settings.fogHue = Float(min(max($0, 0), 1)) }
                ), in: 0...1)
                .tint(Color(hue: Double(model.settings.fogHue), saturation: 0.82, brightness: 1))
                Circle()
                    .fill(Color(hue: Double(model.settings.fogHue), saturation: 0.82, brightness: 1))
                    .frame(width: 12, height: 12)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(gold.opacity(0.5), lineWidth: 1))
    }

    private func finderProjectedPoint() -> (point: CGPoint, behind: Bool)? {
        guard let world = model.finder.estimate?.worldPosition else { return nil }
        return model.ar.project(world)
    }

    private var tripwirePanel: some View {
        let armed = model.settings.bleTripwireEnabled
        let tripped = armed && model.ble.devices.contains(where: { $0.isTripwireAnchor && $0.isTriggered })
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("TRIPWIRE")
                    .font(.system(size: 10, weight: .black, design: .monospaced))
                    .foregroundColor(tripped ? Color(red: 1.0, green: 0.13, blue: 0.20) : Color(red: 1.0, green: 0.55, blue: 0.1))
                Spacer()
                Button {
                    model.settings.bleTripwireEnabled.toggle()
                } label: {
                    Text(armed ? "ARMED" : "OFF")
                        .font(.system(size: 10, weight: .black, design: .monospaced))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(armed ? Color(red: 1.0, green: 0.55, blue: 0.1).opacity(0.9) : Color.white.opacity(0.14))
                        .foregroundColor(armed ? .black : .white)
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
            }
            Text("Anchors \(model.ble.tripwireAnchorCount) · muted stationary \(model.ble.stationaryMutedCount)")
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundColor(.white)
            Text(tripped ? "BODY DIP TRIGGER" : (armed ? "Watching stationary anchors" : "Tripwire idle"))
                .font(.system(size: 10, weight: .black, design: .monospaced))
                .foregroundColor(tripped ? Color(red: 1.0, green: 0.13, blue: 0.20) : .white.opacity(0.8))
            if !model.ble.lastTripwireDipLabel.isEmpty {
                Text(String(format: "%@  Δ%+.1f dBm", model.ble.lastTripwireDipLabel, model.ble.lastTripwireDipDelta))
                    .font(.system(size: 10, weight: .black, design: .monospaced))
                    .foregroundColor(Color(red: 1.0, green: 0.13, blue: 0.20))
                    .lineLimit(1)
            }
            BLEDeltaPulseLine(samples: model.ble.deltaPulse,
                              threshold: BLEScannerManager.tripwireDipThreshold(sensitivity: Float(model.settings.bleTriggerThresholdDBm)),
                              triggered: tripped)
                .frame(height: 36)
            HStack(spacing: 8) {
                Text("SENS")
                    .font(.system(size: 9, weight: .black, design: .monospaced))
                    .foregroundColor(.white.opacity(0.75))
                Slider(value: Binding(
                    get: { model.settings.bleTriggerThresholdDBm },
                    set: { model.settings.bleTriggerThresholdDBm = min(max($0, 2.0), 10.0) }
                ), in: 2.0...10.0)
                .tint(tripped ? Color(red: 1.0, green: 0.13, blue: 0.20) : Color(red: 1.0, green: 0.55, blue: 0.1))
                Text(String(format: "%.1f dBm", model.settings.bleTriggerThresholdDBm))
                    .font(.system(size: 9, weight: .heavy, design: .monospaced))
                    .foregroundColor(Color(red: 1.0, green: 0.8, blue: 0.3))
                    .frame(width: 58, alignment: .trailing)
            }
        }
        .padding(10)
        .background(.ultraThinMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke((tripped ? Color(red: 1.0, green: 0.13, blue: 0.20) : Color.white).opacity(tripped ? 0.85 : 0.22), lineWidth: 1))
    }

    private var topBar: some View {
        HStack(spacing: 6) {
            hudToggleButton
            Text("ROOMPULSE")
                .font(.system(size: 13, weight: .black, design: .monospaced))
                .foregroundColor(Color(red: 0.2, green: 1.0, blue: 0.9))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Spacer(minLength: 2)
            viewModeButton
            devicesButton
            pingSoundButton
            modsButton
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 6)
        .background(.ultraThinMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.white.opacity(0.18), lineWidth: 1))
    }

    // MARK: - Telemetry

    private var telemetryCard: some View {
        let ts = model.targets
        let nearest = ts.min { $0.distance < $1.distance }
        return VStack(alignment: .leading, spacing: 4) {
            Text("TELEMETRY")
                .font(.system(size: 10, weight: .black, design: .monospaced))
                .foregroundColor(Color(red: 0.2, green: 1.0, blue: 0.9))
            line("MESH", model.ar.meshModeText + " · \(model.ar.persistedMeshCount) chunks")
            line("BLE", "\(model.settings.bleSpamTitle) · \(model.ble.bluetoothStateText) · \(model.ble.packetRate) pkt/s · \(model.targets.count) live")
            line("UWB", model.uwb.statusText)
            line("FINDER", model.finder.statusText)
            line("TARGETS", "\(ts.count)")
            if let n = nearest {
                line("NEAREST", "\(n.kind.rawValue) " + String(format: "%.2fm", n.distance))
                if let r = n.rssi { line("RSSI", String(format: "%.0f dBm", r)) }
            }
            if !model.fusion.fusedTargets.isEmpty {
                Divider().background(Color.green)
                Text("FUSED TARGETS")
                    .font(.system(size: 9, weight: .black, design: .monospaced))
                    .foregroundColor(Color(red: 0.2, green: 1.0, blue: 0.9))
                ForEach(model.fusion.fusedTargets.prefix(4)) { f in
                    Text("\(f.sourceTag) \(f.label) " + String(format: "%.1fm", f.distance) + " \(f.confidencePercent)%")
                        .lineLimit(1)
                }
            }
            line("BEACON", model.beacon.statusText)
            line("RF MAP", (model.rf.enabled ? "ON" : "OFF") + " · \(model.ar.rfCloudCount) clouds")
            line("RF", "\(model.rf.intensityPercent)% \(model.rf.bandText)"
                 + (model.rf.strongestRSSI.map { String(format: " %.0fdBm", $0) } ?? ""))
            if model.sonarOn {
                Divider().background(Color.green)
                line("SONAR", model.sonar.statusText)
                line("WALL", model.sonar.wallDistance.map { String(format: "%.2fm", $0) } ?? "--")
                SonarScope(waveform: model.sonar.waveform, peakIndex: model.sonar.peakIndex)
                    .frame(width: 150, height: 44)
            }
        }
        .font(.system(size: 10, design: .monospaced))
        .foregroundColor(.white)
        .padding(10)
        .frame(width: 180, alignment: .leading)
        .background(Color.black.opacity(0.5))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.green.opacity(0.4), lineWidth: 1))
    }

    private func line(_ k: String, _ v: String) -> some View {
        HStack(alignment: .top, spacing: 4) {
            Text(k).foregroundColor(.green.opacity(0.8)).frame(width: 52, alignment: .leading)
            Text(v).lineLimit(2)
        }
    }
}

struct HUDTabPill: View {
    let title: String
    let expanded: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text("\(title) \(expanded ? "▴" : "▾")")
                .font(.system(size: 12, weight: .black, design: .monospaced))
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .frame(minHeight: 40)
                .background(.ultraThinMaterial)
                .foregroundColor(.white)
                .clipShape(Capsule())
                .overlay(Capsule().stroke(Color(red: 0.2, green: 1.0, blue: 0.9).opacity(0.7), lineWidth: 1.2))
                .shadow(color: Color.black.opacity(0.35), radius: 6, y: 2)
        }
        .buttonStyle(.plain)
    }
}

struct ToggleChip: View {
    let title: String
    let isOn: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(isOn ? Color(red: 0.1, green: 0.8, blue: 0.7).opacity(0.85) : Color.white.opacity(0.12))
                .foregroundColor(isOn ? .black : .white)
                .clipShape(Capsule())
                .overlay(Capsule().stroke(Color.white.opacity(0.3), lineWidth: 1))
        }
        .buttonStyle(.plain)
    }
}

struct AimCrosshair: View {
    var arrowAngle: Double? = nil
    var closer: Bool? = nil

    var body: some View {
        ZStack {
            Circle()
                .fill(Color.white.opacity(0.9))
                .frame(width: 5, height: 5)
            if let angle = arrowAngle, angle.isFinite {
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .black))
                    .foregroundColor(arrowColor)
                    .shadow(color: arrowColor.opacity(0.8), radius: 4)
                    .rotationEffect(.radians(angle))
                    .offset(x: CGFloat(cos(angle)) * 22, y: CGFloat(sin(angle)) * 22)
            }
        }
    }

    private var arrowColor: Color {
        if closer == true { return Color(red: 1.0, green: 0.133, blue: 0.20) }
        if closer == false { return Color(red: 0.25, green: 0.72, blue: 0.68) }
        return Color.white.opacity(0.9)
    }
}

struct CategoryFilterBar: View {
    @ObservedObject var settings: ModMenuSettings

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(DeviceCategory.allCases) { category in
                    let on = settings.isCategoryVisible(category)
                    Button {
                        settings.toggleCategory(category)
                    } label: {
                        Text(category.toggleTitle)
                            .font(.system(size: 11, weight: .black, design: .monospaced))
                            .lineLimit(1)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(on ? tint(category).opacity(0.9) : Color.white.opacity(0.12))
                            .foregroundColor(on ? .black : .white)
                            .clipShape(Capsule())
                            .overlay(Capsule().stroke(tint(category).opacity(on ? 0.95 : 0.45), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func tint(_ category: DeviceCategory) -> Color {
        switch category {
        case .phone: return Color(red: 1.0, green: 0.133, blue: 0.20)
        case .laptop: return Color(red: 0.25, green: 0.55, blue: 1.0)
        case .tvAudio: return Color(red: 1.0, green: 0.72, blue: 0.18)
        case .routerOther: return Color(red: 0.2, green: 0.85, blue: 0.78)
        }
    }
}

/// Floating label only. Device geometry is the 3D brick in RealityKit.
struct DeviceLabelView: View {
    let item: ReticleItem

    private var color: Color {
        if item.isTriggered { return Color(red: 1.0, green: 0.133, blue: 0.20) }
        if item.isPhoneDevice || item.kind == .friend { return Color(red: 1.0, green: 0.133, blue: 0.20) }
        switch item.kind {
        case .uwb: return Color(red: 1.0, green: 0.75, blue: 0.15)
        case .appleBLE, .ble, .friend: return Color(red: 0.25, green: 0.75, blue: 0.7).opacity(0.85)
        }
    }

    var body: some View {
        Group {
            if item.showsLabel {
                Text(item.text)
                    .font(.system(size: item.compactLabel ? 9 : 10, weight: .heavy, design: .monospaced))
                    .foregroundColor(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(Color.black.opacity(item.highlighted || item.isTriggered ? 0.82 : 0.55))
                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(color, lineWidth: item.isTriggered ? 2.0 : (item.highlighted ? 1.6 : 1)))
                    .clipShape(RoundedRectangle(cornerRadius: 4))
            }
        }
        .opacity(item.behind ? 0.7 : 1)
    }
}

struct SonarScope: View {
    let waveform: [Float]
    let peakIndex: Int?

    var body: some View {
        Canvas { ctx, size in
            var base = Path()
            base.move(to: CGPoint(x: 0, y: size.height - 1))
            base.addLine(to: CGPoint(x: size.width, y: size.height - 1))
            ctx.stroke(base, with: .color(.green.opacity(0.3)), lineWidth: 1)
            guard !waveform.isEmpty else { return }
            let n = waveform.count
            var p = Path()
            for (i, v) in waveform.enumerated() {
                let x = size.width * CGFloat(i) / CGFloat(max(n - 1, 1))
                let y = size.height - 2 - CGFloat(v) * (size.height - 4)
                if i == 0 { p.move(to: CGPoint(x: x, y: y)) } else { p.addLine(to: CGPoint(x: x, y: y)) }
            }
            ctx.stroke(p, with: .color(Color(red: 0.2, green: 1.0, blue: 0.9)), lineWidth: 1.2)
            if let pk = peakIndex {
                let x = size.width * CGFloat(pk) / CGFloat(max(n - 1, 1))
                var l = Path()
                l.move(to: CGPoint(x: x, y: 0))
                l.addLine(to: CGPoint(x: x, y: size.height))
                ctx.stroke(l, with: .color(.orange), lineWidth: 1)
            }
        }
        .background(Color.black.opacity(0.4))
    }
}
