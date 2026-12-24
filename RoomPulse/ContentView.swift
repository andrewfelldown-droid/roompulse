import SwiftUI
import ARKit
import Combine
import simd

struct ReticleItem: Identifiable {
    let id: String
    let kind: TargetKind
    let text: String
    let point: CGPoint
    let behind: Bool
    let distance: Float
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
    @Published var targets: [SensorTarget] = []

    private var started = false

    init() {
        ar.onFrame = { [weak self] t in
            guard let self = self else { return }
            self.ble.currentYaw = SensorMath.cameraYaw(t)
            self.uwb.cameraTransform = t
        }
        rf.attach(ar: ar)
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
        ar.orbLaunchSpeed = s.orbLaunchSpeed
        ar.orbRestitution = s.orbRestitution
        ar.setRFCloudOpacity(s.rfCloudOpacity)

        if ble.enabled != s.bleScanEnabled { ble.enabled = s.bleScanEnabled }
        if ble.appleOnly != s.bleAppleOnly { ble.appleOnly = s.bleAppleOnly }
        ble.smoothingAlpha = Float(s.bleSmoothing)
        ble.pathLossExponent = Float(s.blePathLossExponent)

        if beacon.txEnabled != s.beaconTxEnabled { beacon.txEnabled = s.beaconTxEnabled }
        beacon.pingBurstCount = s.pingBurstCount

        if uwb.enabled != s.uwbEnabled {
            uwb.enabled = s.uwbEnabled
        } else if started && s.uwbEnabled {
            uwb.start()
        }

        sonar.chirpGain = s.sonarChirpGain
        sonar.sensitivity = s.sonarSensitivity
        if started {
            if s.sonarEnabled && !sonar.running { sonar.start() }
            if !s.sonarEnabled && sonar.running { sonar.stop() }
        }

        env.anomalyThresholdUT = Float(s.magAnomalyThresholdUT)
        env.spikeThresholdKPa = Float(s.baroSpikeThresholdKPa)
        env.setMagnetometerEnabled(s.magnetometerEnabled)
        env.setBarometerEnabled(s.barometerEnabled)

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
        if settings.uwbEnabled { uwb.start() }
        if settings.beaconTxEnabled { beacon.start() }
        if settings.sonarEnabled { sonar.start() }
        env.start()
    }

    func sendPing() {
        beacon.ping()
    }

    func allTargets() -> [SensorTarget] {
        var list = uwb.targets()
        if bleOn { list += ble.targets() }
        if !uwbOn { list.removeAll { $0.isUWB } }
        return list
    }

    /// Called by the HUD refresh timer (~15 Hz) to recompute projected reticles and radar blips.
    func refreshOverlays() {
        let ts = allTargets()
        targets = ts
        let cam = ar.cameraTransform
        var newReticles: [ReticleItem] = []
        var newBlips: [RadarBlip] = []
        let viewBounds = ar.arView.bounds

        for t in ts {
            // Radar bearing
            var bearing: Float? = nil
            if let p = t.worldPosition {
                bearing = SensorMath.relativeBearing(to: p, camera: cam)
            } else if let dir = t.relativeDirection {
                bearing = atan2(dir.x, -dir.z)
            } else if let yaw = t.worldYaw {
                bearing = SensorMath.wrapAngle(yaw - SensorMath.cameraYaw(cam))
            }
            if let b = bearing {
                newBlips.append(RadarBlip(id: t.id, kind: t.kind, distance: t.distance, bearing: b))
            }

            // Screen reticle (through-wall overlay, always drawn on top of the AR view)
            guard let world = ar.worldPosition(for: t), let proj = ar.project(world) else { continue }
            var pt = proj.point
            if viewBounds.width > 0 {
                pt.x = min(max(pt.x, 40), viewBounds.width - 40)
                pt.y = min(max(pt.y, 120), viewBounds.height - 160)
            }
            let tag: String
            switch t.kind {
            case .uwb: tag = "UWB LOCK"
            case .appleBLE: tag = "APPLE DEVICE"
            case .ble: tag = "BLE DEVICE"
            case .friend: tag = "RP FRIEND"
            }
            let name = t.kind == .uwb ? "" : " \(t.label)"
            let text = "\(tag)\(name) · " + String(format: "%.2fm", t.distance) + (proj.behind ? " ◂ BEHIND" : "")
            newReticles.append(ReticleItem(id: t.id, kind: t.kind, text: text, point: pt, behind: proj.behind, distance: t.distance))
        }
        // Magnetic anomaly markers projected as overlay labels too (they are visible 3D objects on the wall).
        reticles = newReticles
        blips = newBlips
        handleRound2Events()
    }

    private func handleRound2Events() {
        // Incoming friend ping
        if ble.friendPingFlashTrigger != lastSeenPingTrigger {
            lastSeenPingTrigger = ble.friendPingFlashTrigger
            friendPingName = ble.lastFriendPingName
            friendPingFlashID += 1
            friendPingVisible = true
            FriendPingSound.shared.chime()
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
        // Round 3: RF heatmap intensity + distance-gated cloud placement.
        rf.updateIntensity(devices: bleOn ? ble.devices : [], scanning: bleOn && ble.enabled)
        rf.tick(cameraTransform: ar.cameraTransform, trackingNormal: ar.trackingText == "Tracking")
        // Fusion update
        fusion.update(lidarRange: ar.centerWallDistance,
                      sonarRange: sonarOn ? sonar.estimatedDistanceMeters : nil,
                      uwbTargets: uwbOn ? uwb.targets() : [],
                      bleTargets: bleOn ? ble.targets() : [],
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
}


struct ContentView: View {
    @StateObject private var model = AppModel()
    @State private var heartbeatExpanded = false
    @State private var showCallsignEditor = false
    @State private var callsignDraft = ""
    @State private var showModMenu = false
    private let refresh = Timer.publish(every: 1.0 / 15.0, on: .main, in: .common).autoconnect()

    var body: some View {
        ZStack {
            ARViewport(manager: model.ar)
                .ignoresSafeArea()

            // Through-wall reticles overlay (drawn above AR so LiDAR occlusion never hides them)
            ForEach(model.reticles) { r in
                ReticleView(item: r)
                    .position(r.point)
                    .allowsHitTesting(false)
            }

            if model.friendPingVisible {
                FriendPingFlashView(name: model.friendPingName)
                    .id(model.friendPingFlashID)
                    .ignoresSafeArea()
            }

            VStack(spacing: 8) {
                topBar
                FusionBarView(model: model, showCallsignEditor: $showCallsignEditor)
                Spacer()
                HStack(alignment: .bottom) {
                    HeartbeatSensorView(blips: model.blips, soundEnabled: true, expanded: $heartbeatExpanded,
                                        maxRangeMeters: model.settings.radarMaxRangeM,
                                        sweepSpeed: model.settings.radarSweepSpeed)
                    Spacer()
                    telemetryCard
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)
            .padding(.bottom, 12)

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
            }
            .font(.system(size: 12, weight: .black, design: .monospaced))
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Color(red: 1.0, green: 0.55, blue: 0.1))
            .foregroundColor(.black)
            .clipShape(Capsule())
            .shadow(color: Color.orange.opacity(0.8), radius: 6)
        }
        .buttonStyle(.plain)
    }

    private var topBar: some View {
        VStack(spacing: 6) {
            HStack {
                Text("ROOMPULSE")
                    .font(.system(size: 14, weight: .black, design: .monospaced))
                    .foregroundColor(Color(red: 0.2, green: 1.0, blue: 0.9))
                Spacer()
                Text(model.ar.trackingText.uppercased())
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundColor(.white.opacity(0.8))
                modsButton
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    // Round 4: top-bar chips read/write ModMenuSettings (same source as the MODS menu).
                    ToggleChip(title: "LiDAR Mesh", isOn: model.settings.lidarMeshEnabled) {
                        model.settings.lidarMeshEnabled.toggle()
                    }
                    ToggleChip(title: "BLE Phones", isOn: model.settings.bleScanEnabled) {
                        model.settings.bleScanEnabled.toggle()
                    }
                    ToggleChip(title: model.settings.bleAppleOnly ? "Filter: Apple" : "Filter: All BLE", isOn: model.settings.bleAppleOnly) {
                        model.settings.bleAppleOnly.toggle()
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
                    ToggleChip(title: "Clear (\(model.ar.orbCount + model.ar.markerCount + model.ar.rfCloudCount))", isOn: false) {
                        model.ar.clearOrbs()
                        model.rf.clearClouds()
                        model.objectWillChange.send()
                    }
                }
            }
            Text("Tap anywhere to launch a neon orb")
                .font(.system(size: 10, design: .monospaced))
                .foregroundColor(.white.opacity(0.6))
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(10)
        .background(Color.black.opacity(0.45))
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    // MARK: - Telemetry

    private var telemetryCard: some View {
        let ts = model.targets
        let nearest = ts.min { $0.distance < $1.distance }
        return VStack(alignment: .leading, spacing: 4) {
            Text("TELEMETRY")
                .font(.system(size: 10, weight: .black, design: .monospaced))
                .foregroundColor(Color(red: 0.2, green: 1.0, blue: 0.9))
            line("MESH", model.ar.meshModeText)
            line("BLE", "\(model.ble.bluetoothStateText) · \(model.ble.devices.count) dev")
            line("UWB", model.uwb.statusText)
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

/// X-ray through-wall glowing reticle + pulse ring.
struct ReticleView: View {
    let item: ReticleItem
    @State private var pulse = false

    private var color: Color {
        switch item.kind {
        case .uwb: return Color(red: 1.0, green: 0.75, blue: 0.15)
        case .appleBLE: return Color(red: 0.15, green: 1.0, blue: 1.0)
        case .ble: return Color(red: 0.5, green: 1.0, blue: 0.4)
        case .friend: return Color(red: 1.0, green: 0.3, blue: 0.85)
        }
    }

    var body: some View {
        VStack(spacing: 4) {
            ZStack {
                Circle()
                    .stroke(color.opacity(0.8), lineWidth: 2)
                    .frame(width: 70, height: 70)
                    .scaleEffect(pulse ? 1.25 : 0.7)
                    .opacity(pulse ? 0.0 : 0.9)
                Circle()
                    .stroke(color, lineWidth: 2.5)
                    .frame(width: 44, height: 44)
                    .shadow(color: color, radius: 10)
                if item.kind == .uwb {
                    Rectangle()
                        .stroke(color, lineWidth: 2)
                        .frame(width: 18, height: 18)
                        .rotationEffect(.degrees(45))
                        .shadow(color: color, radius: 8)
                } else {
                    Circle()
                        .fill(color)
                        .frame(width: 10, height: 10)
                        .shadow(color: color, radius: 8)
                }
                ForEach(0..<4, id: \.self) { i in
                    Rectangle()
                        .fill(color)
                        .frame(width: 2, height: 10)
                        .offset(y: -28)
                        .rotationEffect(.degrees(Double(i) * 90))
                }
            }
            Text(item.text)
                .font(.system(size: 10, weight: .heavy, design: .monospaced))
                .foregroundColor(.white)
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(Color.black.opacity(0.6))
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(color, lineWidth: 1))
                .clipShape(RoundedRectangle(cornerRadius: 4))
        }
        .opacity(item.behind ? 0.7 : 1)
        .onAppear {
            withAnimation(.easeOut(duration: 1.2).repeatForever(autoreverses: false)) { pulse = true }
        }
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
