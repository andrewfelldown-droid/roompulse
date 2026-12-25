import Foundation
import UIKit
import ARKit
import RealityKit
import Combine
import simd

/// Owns the RealityKit ARView: LiDAR scene reconstruction, neon mesh visualization,
/// physics orbs that bounce off real surfaces, and world positions for through-wall beacons.
final class ARLiDARManager: NSObject, ObservableObject, ARSessionDelegate {

    @Published private(set) var meshModeText: String = "Starting AR"
    @Published private(set) var trackingText: String = "Initializing"
    @Published private(set) var orbCount: Int = 0
    @Published private(set) var centerWallDistance: Float? = nil
    @Published private(set) var centerWallWorldPosition: SIMD3<Float>? = nil
    @Published private(set) var markerCount: Int = 0
    @Published private(set) var gMarkerCount: Int = 0
    @Published private(set) var pinCount: Int = 0
    private var lastCenterRayTime: TimeInterval = 0
    private var markers: [PlacedPinRecord] = []
    private var gMarkers: [PlacedPinRecord] = []
    private var pinOrder: [PlacedPin] = []
    private let maxMarkers = 30
    private var lastAutoMarkerTime = Date.distantPast
    private var lastAutoMarkerPosition: SIMD3<Float>? = nil
    private var lastAutoGMarkerTime = Date.distantPast
    private var lastAutoGMarkerPosition: SIMD3<Float>? = nil

    // Round 3: 3D RF heatmap clouds.
    @Published private(set) var rfCloudCount: Int = 0
    private var rfClouds: [ModelEntity] = []
    /// Round 4: each cloud's base color, kept so the opacity slider can restyle live clouds.
    private var rfCloudColors: [UIColor] = []
    /// Round 4 mod settings.
    var orbLaunchSpeed: Float = 7.5
    var orbRestitution: Float = 0.72
    private(set) var rfCloudOpacity: Float = 0.38
    private let maxRFClouds = 120

    @Published var meshVisible: Bool = true {
        didSet { applyMeshVisibility() }
    }
    /// When Barometer mode is open, keep the scanned LiDAR room mesh on screen.
    var barometerKeepsMesh: Bool = false {
        didSet { applyMeshVisibility() }
    }
    @Published private(set) var persistedMeshCount: Int = 0
    var meshViewMode: MeshViewMode = .wireframe {
        didSet { applyMeshVisibility() }
    }
    var meshOpacity: Float = 0.55 {
        didSet { applyMeshVisibility() }
    }
    var orbTapEnabled: Bool = false

    let arView: ARView
    private let orbAnchor = AnchorEntity(world: SIMD3<Float>(repeating: 0))
    private let meshAnchor = AnchorEntity(world: SIMD3<Float>(repeating: 0))
    private let bleAnchor = AnchorEntity(world: SIMD3<Float>(repeating: 0))
    private let baroAnchor = AnchorEntity(world: SIMD3<Float>(repeating: 0))
    private var baroTrails: [BaroTrailNode] = []
    private let maxBaroTrails = 48
    private var orbs: [ModelEntity] = []
    private let maxOrbs = 24
    private var persistedMeshes: [UUID: PersistentMeshChunk] = [:]
    private var lastMeshRebuild: [UUID: TimeInterval] = [:]

    private var bleMarkers: [String: ModelEntity] = [:]

    /// Latest camera transform (world). Updated every AR frame on the main thread.
    private(set) var cameraTransform: simd_float4x4 = matrix_identity_float4x4
    var onFrame: ((simd_float4x4) -> Void)?

    override init() {
        arView = ARView(frame: .zero, cameraMode: .ar, automaticallyConfigureSession: false)
        super.init()
        arView.session.delegate = self
        arView.session.delegateQueue = .main
        arView.scene.addAnchor(orbAnchor)
        arView.scene.addAnchor(meshAnchor)
        arView.scene.addAnchor(bleAnchor)
        arView.scene.addAnchor(baroAnchor)
        arView.renderOptions.insert(.disableMotionBlur)

        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        arView.addGestureRecognizer(tap)
    }

    // MARK: - Session

    func start() {
        let config = ARWorldTrackingConfiguration()
        config.worldAlignment = .gravity
        config.planeDetection = [.horizontal, .vertical]
        config.environmentTexturing = .automatic

        if ARWorldTrackingConfiguration.supportsSceneReconstruction(.meshWithClassification) {
            config.sceneReconstruction = .meshWithClassification
            meshModeText = "LiDAR mesh + classification"
        } else if ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh) {
            config.sceneReconstruction = .mesh
            meshModeText = "LiDAR mesh"
        } else {
            meshModeText = "No LiDAR: plane detection"
        }
        if ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) {
            config.frameSemantics.insert(.sceneDepth)
        }
        arView.session.run(config, options: [.resetTracking, .removeExistingAnchors])
        clearPersistedMeshes()

        var opts: ARView.Environment.SceneUnderstanding.Options = []
        opts.insert(.occlusion)
        opts.insert(.physics)
        opts.insert(.receivesLighting)
        opts.insert(.collision)
        arView.environment.sceneUnderstanding.options = opts
        applyMeshVisibility()
    }

    func pause() {
        arView.session.pause()
    }

    private func setTracking(_ text: String) {
        if trackingText != text { trackingText = text }
    }

    private func applyMeshVisibility() {
        // Custom persistent meshes replace the live debug overlay so rooms stay modeled
        // after they leave the ~5 m instant LiDAR window.
        arView.debugOptions.remove(.showSceneUnderstanding)
        let keepForBaro = barometerKeepsMesh
        let show = (meshVisible || keepForBaro) && (meshViewMode != .minimal || keepForBaro)
        let mode: MeshViewMode = (keepForBaro && meshViewMode == .minimal) ? .wireframe : meshViewMode
        for (_, chunk) in persistedMeshes {
            chunk.apply(mode: mode, opacity: meshOpacity, visible: show)
        }
    }

    func setMeshViewMode(_ mode: MeshViewMode) {
        meshViewMode = mode
    }

    func setMeshOpacity(_ opacity: Float) {
        meshOpacity = min(max(opacity, 0.08), 1.0)
    }

    // MARK: - ARSessionDelegate

    func session(_ session: ARSession, didAdd anchors: [ARAnchor]) {
        ingestMeshAnchors(anchors, force: true)
    }

    func session(_ session: ARSession, didUpdate anchors: [ARAnchor]) {
        ingestMeshAnchors(anchors, force: false)
    }

    func session(_ session: ARSession, didRemove anchors: [ARAnchor]) {
        // Keep the last generated mesh so previously scanned rooms stay visible.
        for anchor in anchors {
            guard let mesh = anchor as? ARMeshAnchor, let chunk = persistedMeshes[mesh.identifier] else { continue }
            chunk.root.transform = Transform(matrix: mesh.transform)
        }
    }

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        cameraTransform = frame.camera.transform
        onFrame?(cameraTransform)
        if frame.timestamp - lastCenterRayTime >= 0.1 {
            lastCenterRayTime = frame.timestamp
            updateCenterRaycast()
        }
        switch frame.camera.trackingState {
        case .normal: setTracking("Tracking")
        case .notAvailable: setTracking("Not tracking")
        case .limited(let reason):
            switch reason {
            case .initializing: setTracking("Initializing")
            case .excessiveMotion: setTracking("Move slower")
            case .insufficientFeatures: setTracking("Low features")
            case .relocalizing: setTracking("Relocalizing")
            @unknown default: trackingText = "Limited"
            }
        }
    }

    func session(_ session: ARSession, didFailWithError error: Error) {
        trackingText = "AR error"
    }

    func sessionShouldAttemptRelocalization(_ session: ARSession) -> Bool {
        // Required to be false when this ARSession is shared with NearbyInteraction camera assistance.
        return false
    }

    func sessionWasInterrupted(_ session: ARSession) {
        trackingText = "Interrupted"
    }

    func sessionInterruptionEnded(_ session: ARSession) {
        start()
    }

    // MARK: - Physics orbs

    @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
        guard orbTapEnabled else { return }
        launchOrb()
    }

    func launchOrb() {
        let cam = cameraTransform
        let origin = SensorMath.cameraPosition(cam)
        let forwardRaw = SIMD3<Float>(-cam.columns.2.x, -cam.columns.2.y, -cam.columns.2.z)
        let forwardLen = simd_length(forwardRaw)
        guard origin.x.isFinite, origin.y.isFinite, origin.z.isFinite, forwardLen > 1e-4 else { return }
        let forward = forwardRaw / forwardLen

        let radius: Float = 0.05
        let mesh = MeshResource.generateSphere(radius: radius)
        let palette: [UIColor] = [
            UIColor(red: 0.1, green: 1.0, blue: 0.9, alpha: 1),
            UIColor(red: 1.0, green: 0.2, blue: 0.9, alpha: 1),
            UIColor(red: 0.6, green: 1.0, blue: 0.2, alpha: 1),
            UIColor(red: 1.0, green: 0.75, blue: 0.1, alpha: 1)
        ]
        let color = palette[orbs.count % palette.count]
        let material = UnlitMaterial(color: color)
        let orb = ModelEntity(mesh: mesh, materials: [material])
        orb.name = "rp-orb"

        let shape = ShapeResource.generateSphere(radius: radius)
        let physicsMaterial = PhysicsMaterialResource.generate(friction: 0.4, restitution: orbRestitution)
        orb.generateCollisionShapes(recursive: false)
        orb.physicsBody = PhysicsBodyComponent(shapes: [shape], mass: 0.15, material: physicsMaterial, mode: .dynamic)
        if var body = orb.physicsBody {
            if #available(iOS 18.0, *) { body.linearDamping = 0.05 }
            orb.physicsBody = body
        }

        orb.position = origin + forward * 0.25
        orbAnchor.addChild(orb)
        // Orb mass is 0.15 kg, so impulse = mass * launch speed (m/s) from the mod menu.
        orb.applyLinearImpulse(forward * (0.15 * orbLaunchSpeed), relativeTo: nil)

        orbs.append(orb)
        if orbs.count > maxOrbs {
            let old = orbs.removeFirst()
            old.removeFromParent()
        }
        orbCount = orbs.count
    }

    func clearOrbs() {
        for o in orbs { o.removeFromParent() }
        orbs.removeAll()
        orbCount = 0
        clearMarkers()
        clearRFClouds()
    }

    // MARK: - Round 3: 3D RF heatmap clouds

    /// Drops a translucent glowing RF cloud sphere at a world position.
    /// Radius 0.16...0.28 m scaled by intensity; color by band:
    /// weak (< 0.33) deep blue, medium (0.33...0.66) cyan/neon green, strong (> 0.66) orange/magenta.
    /// Capped at 120 clouds; the oldest is recycled first.
    func placeRFCloud(at position: SIMD3<Float>, intensity: Float) {
        let t = min(max(intensity, 0), 1)
        let radius: Float = 0.16 + 0.12 * t
        let base: UIColor
        if t < 0.33 {
            base = UIColor(red: 0.08, green: 0.18, blue: 0.85, alpha: 1)   // cool deep blue
        } else if t <= 0.66 {
            base = UIColor(red: 0.10, green: 0.95, blue: 0.70, alpha: 1)   // electric cyan / neon green
        } else {
            base = UIColor(red: 1.00, green: 0.30, blue: 0.60, alpha: 1)   // hot orange / magenta
        }
        var core = UnlitMaterial(color: base.withAlphaComponent(CGFloat(rfCloudOpacity)))
        core.blending = .transparent(opacity: .init(floatLiteral: rfCloudOpacity))
        let cloud = ModelEntity(mesh: MeshResource.generateSphere(radius: radius), materials: [core])
        cloud.name = "rp-rf"
        cloud.position = position

        // Soft outer halo for the glow look.
        let haloAlpha = rfCloudOpacity * 0.37
        var halo = UnlitMaterial(color: base.withAlphaComponent(CGFloat(haloAlpha)))
        halo.blending = .transparent(opacity: .init(floatLiteral: haloAlpha))
        let glow = ModelEntity(mesh: MeshResource.generateSphere(radius: radius * 1.35), materials: [halo])
        glow.name = "rp-rf"
        cloud.addChild(glow)

        orbAnchor.addChild(cloud)
        rfClouds.append(cloud)
        rfCloudColors.append(base)
        if rfClouds.count > maxRFClouds {
            rfClouds.removeFirst().removeFromParent()
            rfCloudColors.removeFirst()
        }
        rfCloudCount = rfClouds.count
    }

    func clearRFClouds() {
        for c in rfClouds { c.removeFromParent() }
        rfClouds.removeAll()
        rfCloudColors.removeAll()
        rfCloudCount = 0
    }

    /// Round 4: apply a new cloud opacity to every existing RF cloud (core + halo).
    func setRFCloudOpacity(_ opacity: Float) {
        let o = min(max(opacity, 0.05), 1.0)
        guard abs(o - rfCloudOpacity) > 0.001 else { return }
        rfCloudOpacity = o
        for (i, cloud) in rfClouds.enumerated() where i < rfCloudColors.count {
            let base = rfCloudColors[i]
            var core = UnlitMaterial(color: base.withAlphaComponent(CGFloat(o)))
            core.blending = .transparent(opacity: .init(floatLiteral: o))
            cloud.model?.materials = [core]
            if let glow = cloud.children.first as? ModelEntity {
                let h = o * 0.37
                var halo = UnlitMaterial(color: base.withAlphaComponent(CGFloat(h)))
                halo.blending = .transparent(opacity: .init(floatLiteral: h))
                glow.model?.materials = [halo]
            }
        }
    }

    // MARK: - Center-screen LiDAR raycast (~10 Hz)

    /// Casts a ray from the camera straight ahead into the scene (LiDAR mesh collision + orbs)
    /// and falls back to ARKit plane raycasts. Returns the nearest hit on real-world geometry.
    func centerRayHit() -> (position: SIMD3<Float>, distance: Float)? {
        let cam = cameraTransform
        let origin = SensorMath.cameraPosition(cam)
        let forwardRaw = SIMD3<Float>(-cam.columns.2.x, -cam.columns.2.y, -cam.columns.2.z)
        let forwardLen = simd_length(forwardRaw)
        guard origin.x.isFinite, origin.y.isFinite, origin.z.isFinite, forwardLen > 1e-4 else { return nil }
        let forward = forwardRaw / forwardLen

        let hits = arView.scene.raycast(origin: origin + forward * 0.05,
                                        direction: forward,
                                        length: 15,
                                        query: .all,
                                        mask: .all,
                                        relativeTo: nil)
        for h in hits {
            // Ignore our own orbs / markers.
            if h.entity.name == "rp-orb" || h.entity.name == "rp-marker" || h.entity.name == "rp-rf" || h.entity.name == "rp-ble" || h.entity.name == "rp-mesh" || h.entity.name == "rp-baro" { continue }
            let d = simd_distance(h.position, origin)
            if d > 0.1 { return (h.position, d) }
        }

        // Fallback: ARKit raycast from the screen center against estimated / detected planes.
        let center = CGPoint(x: arView.bounds.midX, y: arView.bounds.midY)
        if center != .zero {
            let results = arView.raycast(from: center, allowing: .estimatedPlane, alignment: .any)
            if let r = results.first {
                let p = SIMD3<Float>(r.worldTransform.columns.3.x, r.worldTransform.columns.3.y, r.worldTransform.columns.3.z)
                let d = simd_distance(p, origin)
                if d > 0.1 { return (p, d) }
            }
        }
        return nil
    }

    private func updateCenterRaycast() {
        if let hit = centerRayHit() {
            if centerWallDistance == nil || abs((centerWallDistance ?? 0) - hit.distance) > 0.01 {
                centerWallDistance = hit.distance
            }
            centerWallWorldPosition = hit.position
        } else {
            if centerWallDistance != nil { centerWallDistance = nil }
            centerWallWorldPosition = nil
        }
    }

    // MARK: - Magnetic anomaly markers

    /// Drops a glowing orange marker on the wall at the center-ray hit point.
    /// Throttled (min 1.5 s and 0.4 m between auto markers) and capped at 30.
    @discardableResult
    func dropMagneticMarker(automatic: Bool) -> Bool {
        dropPin(kind: .mag, automatic: automatic)
    }

    /// Drops a gravity / barometer pin at the center-ray hit point.
    @discardableResult
    func dropGravityMarker(automatic: Bool) -> Bool {
        dropPin(kind: .g, automatic: automatic)
    }

    @discardableResult
    private func dropPin(kind: PinKind, automatic: Bool) -> Bool {
        guard let hit = centerRayHit() else { return false }
        guard hit.position.x.isFinite, hit.position.y.isFinite, hit.position.z.isFinite else { return false }
        if automatic {
            switch kind {
            case .mag:
                if Date().timeIntervalSince(lastAutoMarkerTime) < 1.5 { return false }
                if let last = lastAutoMarkerPosition, simd_distance(last, hit.position) < 0.4 { return false }
            case .g:
                if Date().timeIntervalSince(lastAutoGMarkerTime) < 1.5 { return false }
                if let last = lastAutoGMarkerPosition, simd_distance(last, hit.position) < 0.4 { return false }
            }
        }
        let cam = cameraTransform
        let origin = SensorMath.cameraPosition(cam)
        let delta = origin - hit.position
        let len = simd_length(delta)
        let toCam = len > 1e-4 ? delta / len : SIMD3<Float>(0, 0, 1)

        let coreColor: UIColor
        let ringColor: UIColor
        switch kind {
        case .mag:
            coreColor = UIColor(red: 1.0, green: 0.5, blue: 0.05, alpha: 1)
            ringColor = UIColor(red: 1.0, green: 0.65, blue: 0.1, alpha: 0.35)
        case .g:
            coreColor = UIColor(red: 0.35, green: 0.85, blue: 1.0, alpha: 1)
            ringColor = UIColor(red: 0.45, green: 0.95, blue: 1.0, alpha: 0.35)
        }

        let marker = ModelEntity(mesh: MeshResource.generateSphere(radius: 0.06),
                                 materials: [UnlitMaterial(color: coreColor)])
        marker.name = "rp-marker"
        marker.position = hit.position + toCam * 0.03
        let ring = ModelEntity(mesh: MeshResource.generateSphere(radius: 0.1),
                               materials: [UnlitMaterial(color: ringColor)])
        ring.name = "rp-marker"
        marker.addChild(ring)
        orbAnchor.addChild(marker)

        let id = UUID()
        let record = PlacedPinRecord(id: id, entity: marker)
        switch kind {
        case .mag:
            markers.append(record)
            pinOrder.append(.mag(id))
            if markers.count > maxMarkers {
                let old = markers.removeFirst()
                old.entity.removeFromParent()
                pinOrder.removeAll { $0 == .mag(old.id) }
            }
            markerCount = markers.count
            if automatic {
                lastAutoMarkerTime = Date()
                lastAutoMarkerPosition = hit.position
            }
        case .g:
            gMarkers.append(record)
            pinOrder.append(.g(id))
            if gMarkers.count > maxMarkers {
                let old = gMarkers.removeFirst()
                old.entity.removeFromParent()
                pinOrder.removeAll { $0 == .g(old.id) }
            }
            gMarkerCount = gMarkers.count
            if automatic {
                lastAutoGMarkerTime = Date()
                lastAutoGMarkerPosition = hit.position
            }
        }
        pinCount = pinOrder.count
        return true
    }

    /// Removes the most recently placed MAG or G pin.
    @discardableResult
    func undoLastPin() -> Bool {
        guard let last = pinOrder.popLast() else { return false }
        switch last {
        case .mag(let id):
            if let idx = markers.firstIndex(where: { $0.id == id }) {
                markers[idx].entity.removeFromParent()
                markers.remove(at: idx)
            }
            markerCount = markers.count
        case .g(let id):
            if let idx = gMarkers.firstIndex(where: { $0.id == id }) {
                gMarkers[idx].entity.removeFromParent()
                gMarkers.remove(at: idx)
            }
            gMarkerCount = gMarkers.count
        }
        pinCount = pinOrder.count
        return true
    }

    func clearMarkers() {
        for m in markers { m.entity.removeFromParent() }
        for m in gMarkers { m.entity.removeFromParent() }
        markers.removeAll()
        gMarkers.removeAll()
        pinOrder.removeAll()
        markerCount = 0
        gMarkerCount = 0
        pinCount = 0
        lastAutoMarkerPosition = nil
        lastAutoGMarkerPosition = nil
    }

    // MARK: - Projection helpers

    /// World position of a target. Uses exact UWB / refined BLE world position when available,
    /// otherwise places the BLE estimate along its peak-RSSI heading from the current camera.
    func worldPosition(for target: SensorTarget) -> SIMD3<Float>? {
        if let p = target.worldPosition {
            guard p.x.isFinite, p.y.isFinite, p.z.isFinite else { return nil }
            return p
        }
        guard let yaw = target.worldYaw, yaw.isFinite, target.distance.isFinite else { return nil }
        let cam = cameraTransform
        let origin = SensorMath.cameraPosition(cam)
        guard origin.x.isFinite, origin.y.isFinite, origin.z.isFinite else { return nil }
        let world = origin + SensorMath.direction(forYaw: yaw) * target.distance
        guard world.x.isFinite, world.y.isFinite, world.z.isFinite else { return nil }
        return world
    }

    // MARK: - Persistent LiDAR mesh

    private func ingestMeshAnchors(_ anchors: [ARAnchor], force: Bool) {
        let now = Date().timeIntervalSinceReferenceDate
        for anchor in anchors {
            guard let mesh = anchor as? ARMeshAnchor else { continue }
            if !force, let last = lastMeshRebuild[mesh.identifier], now - last < 0.35 { 
                persistedMeshes[mesh.identifier]?.root.transform = Transform(matrix: mesh.transform)
                continue
            }
            rebuildPersistentMesh(mesh)
            lastMeshRebuild[mesh.identifier] = now
        }
        persistedMeshCount = persistedMeshes.count
    }

    private func rebuildPersistentMesh(_ anchor: ARMeshAnchor) {
        let chunk: PersistentMeshChunk
        if let existing = persistedMeshes[anchor.identifier] {
            chunk = existing
        } else {
            chunk = PersistentMeshChunk()
            meshAnchor.addChild(chunk.root)
            persistedMeshes[anchor.identifier] = chunk
        }
        chunk.root.transform = Transform(matrix: anchor.transform)
        if let solid = LiDARMeshGeometry.triangleMesh(from: anchor.geometry) {
            chunk.solid.model = ModelComponent(mesh: solid, materials: chunk.solid.model?.materials ?? [UnlitMaterial(color: .cyan)])
        }
        if let wire = LiDARMeshGeometry.wireframeMesh(from: anchor.geometry) {
            chunk.wire.model = ModelComponent(mesh: wire, materials: chunk.wire.model?.materials ?? [UnlitMaterial(color: .cyan)])
        }
        let keepForBaro = barometerKeepsMesh
        let show = (meshVisible || keepForBaro) && (meshViewMode != .minimal || keepForBaro)
        let mode: MeshViewMode = (keepForBaro && meshViewMode == .minimal) ? .wireframe : meshViewMode
        chunk.apply(mode: mode, opacity: meshOpacity, visible: show)
    }

    private func clearPersistedMeshes() {
        for (_, chunk) in persistedMeshes { chunk.root.removeFromParent() }
        persistedMeshes.removeAll()
        lastMeshRebuild.removeAll()
        persistedMeshCount = 0
    }

    // MARK: - BLE 3D markers

    func syncBLEMarkers(_ items: [BLEMarkerSnapshot]) {
        var seen = Set<String>()
        for item in items {
            guard item.position.x.isFinite, item.position.y.isFinite, item.position.z.isFinite else { continue }
            seen.insert(item.id)
            let marker: ModelEntity
            if let existing = bleMarkers[item.id] {
                marker = existing
            } else {
                marker = makeBLEMarker()
                bleAnchor.addChild(marker)
                bleMarkers[item.id] = marker
            }
            if simd_distance(marker.position, item.position) > 0.012 {
                marker.position = item.position
            }
            marker.isEnabled = true
            applyBLEMarkerStyle(marker, kind: item.kind, highlighted: item.highlighted || item.isTriggered, isPhone: item.isPhoneDevice, category: item.category, triggered: item.isTriggered, triggerLevel: item.triggerLevel)
            let highlightScale: Float = item.isTriggered ? (1.18 + 0.12 * item.triggerLevel) : (item.highlighted ? 1.12 : 1.0)
            marker.scale = SIMD3<Float>(repeating: highlightScale)
        }
        for (id, marker) in bleMarkers where !seen.contains(id) {
            marker.removeFromParent()
            bleMarkers.removeValue(forKey: id)
        }
    }

    private func makeBLEMarker() -> ModelEntity {
        let brick = ModelEntity(mesh: MeshResource.generateBox(size: SIMD3<Float>(0.07, 0.14, 0.012), cornerRadius: 0.006),
                                materials: [UnlitMaterial(color: UIColor(red: 1.0, green: 0.13, blue: 0.20, alpha: 1))])
        brick.name = "rp-ble"
        let glow = ModelEntity(mesh: MeshResource.generateBox(size: SIMD3<Float>(0.086, 0.156, 0.02), cornerRadius: 0.008),
                               materials: [UnlitMaterial(color: UIColor(red: 1.0, green: 0.13, blue: 0.20, alpha: 0.22))])
        glow.name = "rp-ble-glow"
        brick.addChild(glow)
        return brick
    }

    private func applyBLEMarkerStyle(_ marker: ModelEntity, kind: TargetKind, highlighted: Bool, isPhone: Bool, category: DeviceCategory, triggered: Bool = false, triggerLevel: Float = 0) {
        let color: UIColor
        let size: SIMD3<Float>
        if triggered {
            color = UIColor(red: 1.0, green: 0.133, blue: 0.20, alpha: 1)
            size = isPhone || kind == .friend || category == .phone ? SIMD3<Float>(0.07, 0.14, 0.012) : SIMD3<Float>(0.08, 0.08, 0.02)
        } else if isPhone || kind == .friend || category == .phone {
            color = UIColor(red: 1.0, green: 0.133, blue: 0.20, alpha: 1) // #FF2233
            size = SIMD3<Float>(0.07, 0.14, 0.012)
        } else {
            switch category {
            case .laptop:
                color = UIColor(red: 0.35, green: 0.55, blue: 1.0, alpha: 1)
                size = SIMD3<Float>(0.11, 0.07, 0.012)
            case .tvAudio:
                color = UIColor(red: 1.0, green: 0.72, blue: 0.18, alpha: 1)
                size = SIMD3<Float>(0.12, 0.07, 0.02)
            case .routerOther, .phone:
                color = UIColor(red: 0.25, green: 0.72, blue: 0.68, alpha: highlighted ? 0.9 : 0.7)
                size = SIMD3<Float>(0.06, 0.06, 0.06)
            }
        }
        marker.model?.mesh = MeshResource.generateBox(size: size, cornerRadius: 0.005)
        let coreAlpha: CGFloat = highlighted ? 1.0 : 0.92
        var core = UnlitMaterial(color: color.withAlphaComponent(coreAlpha))
        core.blending = .transparent(opacity: .init(floatLiteral: Float(coreAlpha)))
        marker.model?.materials = [core]
        if let glow = marker.children.first as? ModelEntity {
            glow.model?.mesh = MeshResource.generateBox(size: size + SIMD3<Float>(0.016, 0.016, 0.01), cornerRadius: 0.007)
            let glowAlpha: CGFloat = triggered ? CGFloat(0.28 + 0.35 * min(max(triggerLevel, 0), 1)) : ((isPhone || category == .phone) ? (highlighted ? 0.38 : 0.24) : 0.16)
            var mat = UnlitMaterial(color: color.withAlphaComponent(glowAlpha))
            mat.blending = .transparent(opacity: .init(floatLiteral: Float(glowAlpha)))
            glow.model?.materials = [mat]
        }
    }

    /// Projects a world point to view coordinates. If the point is behind the camera, returns
    /// an edge hint instead (behind = true) so the HUD can still point toward it.
    func project(_ world: SIMD3<Float>) -> (point: CGPoint, behind: Bool)? {
        let cam = cameraTransform
        let inv = simd_inverse(cam)
        let local = inv * SIMD4<Float>(world.x, world.y, world.z, 1)
        let behind = local.z > 0 // ARKit camera looks down -Z
        if !behind, let p = arView.project(world), p.x.isFinite, p.y.isFinite {
            return (p, false)
        }
        // Behind: map lateral offset to left/right screen edge.
        let size = arView.bounds.size
        guard size.width.isFinite, size.height.isFinite, size.width > 1, size.height > 1 else { return nil }
        let x: CGFloat = local.x >= 0 ? max(size.width - 36, 0) : 36
        let y = size.height * 0.5
        guard x.isFinite, y.isFinite else { return nil }
        return (CGPoint(x: x, y: y), true)
    }

    // MARK: - Barometer movement after-image

    /// Drops a short fading ghost/ripple trail in the scanned room when a pressure wave fires.
    func placeBaroAfterImage(cameraTransform: simd_float4x4, intensity: Float) {
        let origin = SensorMath.cameraPosition(cameraTransform)
        var forward = SensorMath.cameraForward(cameraTransform)
        guard origin.x.isFinite, origin.y.isFinite, origin.z.isFinite else { return }
        let len = simd_length(forward)
        guard len > 1e-4 else { return }
        forward /= len
        let strength = min(max(intensity, 0.15), 1)
        let hit = centerRayHit()?.position
        let count = 5
        for i in 0..<count {
            let t = Float(i) / Float(max(count - 1, 1))
            var point = origin + forward * (0.45 + t * 1.6)
            if let hit, hit.x.isFinite {
                point = origin + (hit - origin) * (0.25 + t * 0.7)
            }
            point.y += 0.04 * sin(t * Float.pi)
            guard point.x.isFinite, point.y.isFinite, point.z.isFinite else { continue }
            spawnBaroTrailNode(at: point, intensity: strength * (1 - t * 0.35), delay: TimeInterval(i) * 0.08)
        }
        tickBaroAfterImages()
    }

    func tickBaroAfterImages() {
        let now = Date()
        var kept: [BaroTrailNode] = []
        for node in baroTrails {
            let age = max(0, now.timeIntervalSince(node.born))
            if age >= node.lifetime {
                node.entity.removeFromParent()
                continue
            }
            let remain = min(max(Float(1 - age / node.lifetime), 0), 1)
            let alpha = max(0, node.baseAlpha * remain * remain)
            applyBaroTrailOpacity(node.entity, alpha: alpha)
            let scale = 1 + Float(age) * 0.18
            node.entity.scale = SIMD3<Float>(repeating: scale)
            kept.append(node)
        }
        baroTrails = kept
    }

    func clearBaroAfterImages() {
        for node in baroTrails { node.entity.removeFromParent() }
        baroTrails.removeAll()
    }

    private func spawnBaroTrailNode(at position: SIMD3<Float>, intensity: Float, delay: TimeInterval) {
        let radius: Float = 0.07 + 0.08 * intensity
        let alpha = 0.22 + 0.28 * intensity
        let color = UIColor(red: 0.45, green: 0.95, blue: 1.0, alpha: CGFloat(alpha))
        var core = UnlitMaterial(color: color)
        core.blending = .transparent(opacity: .init(floatLiteral: alpha))
        let node = ModelEntity(mesh: MeshResource.generateSphere(radius: radius), materials: [core])
        node.name = "rp-baro"
        node.position = position
        var haloMat = UnlitMaterial(color: UIColor(red: 0.85, green: 0.45, blue: 1.0, alpha: CGFloat(alpha * 0.45)))
        haloMat.blending = .transparent(opacity: .init(floatLiteral: alpha * 0.45))
        let halo = ModelEntity(mesh: MeshResource.generateSphere(radius: radius * 1.55), materials: [haloMat])
        halo.name = "rp-baro"
        node.addChild(halo)
        baroAnchor.addChild(node)
        baroTrails.append(BaroTrailNode(entity: node, born: Date().addingTimeInterval(delay), lifetime: 3.6, baseAlpha: alpha))
        if baroTrails.count > maxBaroTrails {
            baroTrails.removeFirst().entity.removeFromParent()
        }
    }

    private func applyBaroTrailOpacity(_ entity: ModelEntity, alpha: Float) {
        let a = min(max(alpha, 0), 1)
        var core = UnlitMaterial(color: UIColor(red: 0.45, green: 0.95, blue: 1.0, alpha: CGFloat(a)))
        core.blending = .transparent(opacity: .init(floatLiteral: a))
        entity.model?.materials = [core]
        if let halo = entity.children.first as? ModelEntity {
            let h = a * 0.45
            var mat = UnlitMaterial(color: UIColor(red: 0.85, green: 0.45, blue: 1.0, alpha: CGFloat(h)))
            mat.blending = .transparent(opacity: .init(floatLiteral: h))
            halo.model?.materials = [mat]
        }
    }
}

private struct BaroTrailNode {
    let entity: ModelEntity
    let born: Date
    let lifetime: TimeInterval
    let baseAlpha: Float
}

struct BLEMarkerSnapshot {
    let id: String
    let position: SIMD3<Float>
    let kind: TargetKind
    let highlighted: Bool
    let isPhoneDevice: Bool
    var isLocked: Bool = false
    var category: DeviceCategory = .routerOther
    var isTriggered: Bool = false
    var triggerLevel: Float = 0
}

enum PinKind {
    case mag
    case g
}

enum PlacedPin: Equatable {
    case mag(UUID)
    case g(UUID)
}

private struct PlacedPinRecord {
    let id: UUID
    let entity: ModelEntity
}

private final class PersistentMeshChunk {
    let root = Entity()
    let solid = ModelEntity()
    let wire = ModelEntity()

    init() {
        root.name = "rp-mesh"
        solid.name = "rp-mesh"
        wire.name = "rp-mesh"
        root.addChild(solid)
        root.addChild(wire)
    }

    func apply(mode: MeshViewMode, opacity: Float, visible: Bool) {
        root.isEnabled = visible
        guard visible else { return }
        let o = min(max(opacity, 0.08), 1.0)
        switch mode {
        case .wireframe:
            solid.isEnabled = false
            wire.isEnabled = true
            var mat = UnlitMaterial(color: UIColor(red: 0.15, green: 1.0, blue: 0.85, alpha: CGFloat(o)))
            mat.blending = .transparent(opacity: .init(floatLiteral: o))
            wire.model?.materials = [mat]
        case .xrayGlow:
            solid.isEnabled = true
            wire.isEnabled = true
            var fill = UnlitMaterial(color: UIColor(red: 0.55, green: 0.25, blue: 1.0, alpha: CGFloat(o * 0.38)))
            fill.blending = .transparent(opacity: .init(floatLiteral: min(o * 0.38, 1)))
            solid.model?.materials = [fill]
            var glow = UnlitMaterial(color: UIColor(red: 0.35, green: 1.0, blue: 1.0, alpha: CGFloat(min(o + 0.2, 1))))
            glow.blending = .transparent(opacity: .init(floatLiteral: min(o + 0.2, 1)))
            wire.model?.materials = [glow]
        case .minimal:
            solid.isEnabled = false
            wire.isEnabled = false
        }
    }
}
