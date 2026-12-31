import Foundation
import UIKit
import ARKit
import RealityKit
import Combine
import CoreVideo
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
    private let fogAnchor = AnchorEntity(world: SIMD3<Float>(repeating: 0))
    /// Build 8: world-space pixel fog marking the Phone Finder estimate.
    private var fogVoxels: [ModelEntity] = []
    private var fogCore: ModelEntity?
    private var fogHalo: ModelEntity?
    private var fogEstimate: SIMD3<Float>? = nil
    private var fogUncertainty: Float = 1.2
    private var fogDensity: Float = 0.55
    private var fogHue: Float = 0.52
    private var fogUWBLocked = false
    private var fogPulsePhase: Float = 0
    private var lastFogTick: TimeInterval = 0
    private let maxFogVoxels = 72
    private var movementGhosts: [MovementGhostNode] = []
    private let maxMovementGhosts = 42
    /// Live LiDAR depth-diff movement detector (BARO HB / after-image mode).
    var movementDetectionEnabled: Bool = false {
        didSet {
            if movementDetectionEnabled && !oldValue {
                pendingBaselineLock = true
            }
        }
    }
    @Published private(set) var movementGhostCount: Int = 0
    @Published private(set) var movementBaselineLocked: Bool = false
    @Published private(set) var movementBaselineVoxelCount: Int = 0
    private var pendingBaselineLock = false
    private var baselineVoxels: [VoxelKey: SIMD3<Float>] = [:]
    private var lastDepthDetectTime: TimeInterval = 0
    private var lastDetectCameraPosition: SIMD3<Float>? = nil
    private var lastDetectCameraYaw: Float? = nil
    private var previousMovementKeys: Set<VoxelKey> = []
    private let depthDetectInterval: TimeInterval = 0.125
    private let movementDeltaMeters: Float = 0.18
    private let minMovementRangeMeters: Float = 0.40
    private let voxelCellMeters: Float = 0.10
    private let maxBaselineVoxels = 18_000
    private var orbs: [ModelEntity] = []
    private let maxOrbs = 24
    private var persistedMeshes: [UUID: PersistentMeshChunk] = [:]
    private var lastMeshRebuild: [UUID: TimeInterval] = [:]
    /// Sampled world vertices from every scanned mesh chunk, including rooms that left the live LiDAR window.
    private var meshBaselineSamples: [UUID: [SIMD3<Float>]] = [:]

    private var bleMarkers: [String: ModelEntity] = [:]
    /// Last applied visual style per BLE marker so BLE: ALL does not rebuild meshes every HUD tick.
    private var bleMarkerStyles: [String: BLEMarkerStyleKey] = [:]
    private var bleBoxMeshes: [BLEBoxMeshKey: MeshResource] = [:]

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
        arView.scene.addAnchor(fogAnchor)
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
        // X-Ray ON by default: keep physics / lighting / collision so raycasts and orbs
        // still hit real walls, but never occlude 3D BLE markers, locked targets, or
        // persisted scanned room meshes that sit on the other side of a wall.
        opts.insert(.physics)
        opts.insert(.receivesLighting)
        opts.insert(.collision)
        arView.environment.sceneUnderstanding.options = opts
        applyMeshVisibility()
        clearMovementBaseline()
        if movementDetectionEnabled {
            pendingBaselineLock = true
        }
    }

    func pause() {
        arView.session.pause()
    }

    private func setTracking(_ text: String) {
        if trackingText != text { trackingText = text }
    }

    private func resolvedMeshPresentation() -> (show: Bool, mode: MeshViewMode, nativeWireframe: Bool) {
        let keepForBaro = barometerKeepsMesh
        let show = (meshVisible || keepForBaro) && (meshViewMode != .minimal || keepForBaro)
        let mode: MeshViewMode = (keepForBaro && meshViewMode == .minimal) ? .wireframe : meshViewMode
        return (show, mode, show && mode == .wireframe)
    }

    private func applyMeshVisibility() {
        let presentation = resolvedMeshPresentation()
        if presentation.nativeWireframe {
            // Hardware-accelerated ARKit LiDAR wireframe. Zero CPU mesh rebuilds.
            arView.debugOptions.insert(.showSceneUnderstanding)
        } else {
            arView.debugOptions.remove(.showSceneUnderstanding)
        }
        // Custom persisted meshes are only used for X-Ray Glow. Wireframe mode stays on
        // Apple's native overlay so ARMeshAnchor updates never stall the main thread.
        let showCustom = presentation.show && !presentation.nativeWireframe
        if showCustom && presentation.mode == .xrayGlow {
            ensureCustomMeshesFromSession()
        }
        for (_, chunk) in persistedMeshes {
            chunk.apply(mode: presentation.mode, opacity: meshOpacity, visible: showCustom)
        }
    }

    func setMeshViewMode(_ mode: MeshViewMode) {
        let previous = meshViewMode
        meshViewMode = mode
        if mode == .xrayGlow, previous != .xrayGlow {
            rebuildCustomMeshesFromSession()
        }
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
        tickPixelFog(timestamp: frame.timestamp)
        if frame.timestamp - lastCenterRayTime >= 0.1 {
            lastCenterRayTime = frame.timestamp
            updateCenterRaycast()
        }
        processSceneDepth(frame)
        tickMovementGhosts()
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
        clearMovementGhosts()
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
            if h.entity.name == "rp-orb" || h.entity.name == "rp-marker" || h.entity.name == "rp-rf" || h.entity.name == "rp-ble" || h.entity.name == "rp-mesh" || h.entity.name == "rp-baro" || h.entity.name == "rp-ghost" || h.entity.name == "rp-fog" { continue }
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
            // Keep auto pins on scanned surfaces, never as huge blobs in front of the lens.
            if hit.distance < 0.75 { return false }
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
        let presentation = resolvedMeshPresentation()
        let rebuildCustom = presentation.show && presentation.mode == .xrayGlow
        for anchor in anchors {
            guard let mesh = anchor as? ARMeshAnchor else { continue }
            if !force, let last = lastMeshRebuild[mesh.identifier], now - last < 0.35 {
                persistedMeshes[mesh.identifier]?.root.transform = Transform(matrix: mesh.transform)
                continue
            }
            if rebuildCustom {
                rebuildPersistentMesh(mesh)
            } else {
                ingestLightweightMesh(mesh)
            }
            lastMeshRebuild[mesh.identifier] = now
        }
        persistedMeshCount = max(persistedMeshes.count, meshBaselineSamples.count)
    }

    /// Wireframe / Minimal: keep the static-room baseline without generating CPU meshes.
    private func ingestLightweightMesh(_ anchor: ARMeshAnchor) {
        if let chunk = persistedMeshes[anchor.identifier] {
            chunk.root.transform = Transform(matrix: anchor.transform)
        }
        meshBaselineSamples[anchor.identifier] = LiDARMeshGeometry.sampledWorldPositions(from: anchor, step: 5)
        ingestMeshBaseline(anchor)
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
        meshBaselineSamples[anchor.identifier] = LiDARMeshGeometry.sampledWorldPositions(from: anchor, step: 5)
        ingestMeshBaseline(anchor)
        let presentation = resolvedMeshPresentation()
        let showCustom = presentation.show && !presentation.nativeWireframe
        chunk.apply(mode: presentation.mode, opacity: meshOpacity, visible: showCustom)
    }

    private func rebuildCustomMeshesFromSession() {
        guard let anchors = arView.session.currentFrame?.anchors else { return }
        for anchor in anchors {
            guard let mesh = anchor as? ARMeshAnchor else { continue }
            rebuildPersistentMesh(mesh)
            lastMeshRebuild[mesh.identifier] = Date().timeIntervalSinceReferenceDate
        }
        persistedMeshCount = max(persistedMeshes.count, meshBaselineSamples.count)
    }

    private func ensureCustomMeshesFromSession() {
        guard let anchors = arView.session.currentFrame?.anchors else { return }
        for anchor in anchors {
            guard let mesh = anchor as? ARMeshAnchor else { continue }
            if persistedMeshes[mesh.identifier]?.solid.model == nil {
                rebuildPersistentMesh(mesh)
                lastMeshRebuild[mesh.identifier] = Date().timeIntervalSinceReferenceDate
            }
        }
        persistedMeshCount = max(persistedMeshes.count, meshBaselineSamples.count)
    }

    private func clearPersistedMeshes() {
        for (_, chunk) in persistedMeshes { chunk.root.removeFromParent() }
        persistedMeshes.removeAll()
        lastMeshRebuild.removeAll()
        meshBaselineSamples.removeAll()
        persistedMeshCount = 0
    }

    /// Sampled LiDAR vertices covering every scanned room chunk, used by the Phone Finder grid.
    func scannedRoomSamplePoints() -> [SIMD3<Float>] {
        var out: [SIMD3<Float>] = []
        out.reserveCapacity(meshBaselineSamples.values.reduce(0) { $0 + $1.count })
        for (_, points) in meshBaselineSamples {
            out.append(contentsOf: points)
        }
        if out.isEmpty, let anchors = arView.session.currentFrame?.anchors {
            for anchor in anchors {
                guard let mesh = anchor as? ARMeshAnchor else { continue }
                out.append(contentsOf: LiDARMeshGeometry.sampledWorldPositions(from: mesh, step: 6))
            }
        }
        return out
    }

    // MARK: - Build 8 pixel fog

    /// Places a soft additive voxel cloud at the Phone Finder estimate.
    /// Size tracks uncertainty and shrinks to a tight bright cluster on UWB lock.
    func updatePixelFog(position: SIMD3<Float>?,
                        uncertainty: Float,
                        density: Float,
                        hue: Float,
                        uwbLocked: Bool) {
        guard let position, position.x.isFinite, position.y.isFinite, position.z.isFinite else {
            clearPixelFog()
            return
        }
        fogEstimate = position
        fogUncertainty = min(max(uncertainty, 0.12), 4.0)
        fogDensity = min(max(density, 0.12), 1.0)
        fogHue = min(max(hue, 0), 1)
        fogUWBLocked = uwbLocked
        rebuildPixelFogIfNeeded()
        layoutPixelFog()
    }

    func clearPixelFog() {
        for v in fogVoxels { v.removeFromParent() }
        fogVoxels.removeAll()
        fogCore?.removeFromParent()
        fogHalo?.removeFromParent()
        fogCore = nil
        fogHalo = nil
        fogEstimate = nil
    }

    private func tickPixelFog(timestamp: TimeInterval) {
        guard fogEstimate != nil else { return }
        if lastFogTick == 0 { lastFogTick = timestamp }
        let dt = Float(max(0, timestamp - lastFogTick))
        lastFogTick = timestamp
        fogPulsePhase += dt * (fogUWBLocked ? 3.4 : 2.1)
        if fogPulsePhase > Float.pi * 2 { fogPulsePhase -= Float.pi * 2 }
        applyPixelFogPulse()
    }

    private func rebuildPixelFogIfNeeded() {
        let wanted = fogVoxelCount()
        if fogVoxels.count == wanted, fogCore != nil { return }
        for v in fogVoxels { v.removeFromParent() }
        fogVoxels.removeAll()
        fogCore?.removeFromParent()
        fogHalo?.removeFromParent()

        let color = fogUIColor()
        let core = ModelEntity(mesh: MeshResource.generateSphere(radius: 0.045),
                               materials: [fogMaterial(color: color, alpha: 0.55)])
        core.name = "rp-fog"
        fogAnchor.addChild(core)
        fogCore = core

        let halo = ModelEntity(mesh: MeshResource.generateSphere(radius: 0.11),
                               materials: [fogMaterial(color: color, alpha: 0.16)])
        halo.name = "rp-fog"
        fogAnchor.addChild(halo)
        fogHalo = halo

        for _ in 0..<wanted {
            let voxel = ModelEntity(mesh: MeshResource.generateBox(size: 0.045, cornerRadius: 0.012),
                                    materials: [fogMaterial(color: color, alpha: 0.14)])
            voxel.name = "rp-fog"
            fogAnchor.addChild(voxel)
            fogVoxels.append(voxel)
        }
    }

    private func layoutPixelFog() {
        guard let center = fogEstimate else { return }
        let radius = fogUWBLocked ? max(fogUncertainty, 0.12) : fogUncertainty
        fogCore?.position = center
        fogHalo?.position = center
        let golden = Float.pi * (3 - sqrt(5))
        let n = max(fogVoxels.count, 1)
        for (i, voxel) in fogVoxels.enumerated() {
            let t = (Float(i) + 0.5) / Float(n)
            let y = 1 - 2 * t
            let r = sqrt(max(0, 1 - y * y))
            let theta = golden * Float(i)
            // Fill the uncertainty ball; inner voxels sit closer to the estimate.
            let shell = 0.22 + 0.78 * t
            let offset = SIMD3<Float>(cos(theta) * r, y, sin(theta) * r) * (radius * shell)
            voxel.position = center + offset
            let size: Float = fogUWBLocked ? 0.028 : (0.034 + 0.028 * (1 - fogDensity))
            voxel.scale = SIMD3<Float>(repeating: size / 0.045)
        }
        applyPixelFogPulse()
    }

    private func applyPixelFogPulse() {
        let pulse = 0.86 + 0.14 * sin(fogPulsePhase)
        let color = fogUIColor()
        let coreAlpha: Float = (fogUWBLocked ? 0.62 : 0.38) * pulse
        let haloAlpha: Float = (fogUWBLocked ? 0.22 : 0.12) * pulse
        let voxelAlpha: Float = (fogUWBLocked ? 0.28 : 0.13) * pulse * (0.55 + 0.45 * fogDensity)
        fogCore?.model?.materials = [fogMaterial(color: color, alpha: coreAlpha)]
        fogHalo?.model?.materials = [fogMaterial(color: color, alpha: haloAlpha)]
        let haloScale = (fogUWBLocked ? 1.15 : (1.6 + fogUncertainty * 0.55)) * pulse
        fogHalo?.scale = SIMD3<Float>(repeating: haloScale)
        fogCore?.scale = SIMD3<Float>(repeating: (fogUWBLocked ? 1.05 : 1.25) * pulse)
        for voxel in fogVoxels {
            voxel.model?.materials = [fogMaterial(color: color, alpha: voxelAlpha)]
        }
    }

    private func fogVoxelCount() -> Int {
        let base = fogUWBLocked ? 18 : 36
        let extra = Int((fogDensity * Float(maxFogVoxels - base)).rounded())
        return min(max(base + extra, 12), maxFogVoxels)
    }

    private func fogUIColor() -> UIColor {
        UIColor(hue: CGFloat(fogHue), saturation: 0.82, brightness: 1.0, alpha: 1)
    }

    /// Low-opacity unlit so the fog reads through walls without hiding the mesh.
    /// Scene-understanding occlusion stays off, so these voxels remain visible through real walls.
    private func fogMaterial(color: UIColor, alpha: Float) -> UnlitMaterial {
        let a = min(max(alpha, 0.04), 0.85)
        var mat = UnlitMaterial(color: color.withAlphaComponent(CGFloat(a)))
        mat.blending = .transparent(opacity: .init(floatLiteral: a))
        return mat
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
            let style = BLEMarkerStyleKey(
                kind: item.kind,
                highlighted: item.highlighted || item.isTriggered,
                isPhone: item.isPhoneDevice,
                category: item.category,
                triggered: item.isTriggered,
                triggerBucket: Int((min(max(item.triggerLevel, 0), 1) * 8).rounded())
            )
            if bleMarkerStyles[item.id] != style {
                applyBLEMarkerStyle(marker, kind: item.kind, highlighted: item.highlighted || item.isTriggered, isPhone: item.isPhoneDevice, category: item.category, triggered: item.isTriggered, triggerLevel: item.triggerLevel)
                bleMarkerStyles[item.id] = style
            }
            let highlightScale: Float = item.isTriggered ? (1.18 + 0.12 * item.triggerLevel) : (item.highlighted ? 1.12 : 1.0)
            if abs(marker.scale.x - highlightScale) > 0.01 {
                marker.scale = SIMD3<Float>(repeating: highlightScale)
            }
        }
        for (id, marker) in bleMarkers where !seen.contains(id) {
            marker.removeFromParent()
            bleMarkers.removeValue(forKey: id)
            bleMarkerStyles.removeValue(forKey: id)
        }
    }

    private func makeBLEMarker() -> ModelEntity {
        let brick = ModelEntity(mesh: cachedBLEBox(size: SIMD3<Float>(0.07, 0.14, 0.012), cornerRadius: 0.006),
                                materials: [UnlitMaterial(color: UIColor(red: 1.0, green: 0.13, blue: 0.20, alpha: 1))])
        brick.name = "rp-ble"
        let glow = ModelEntity(mesh: cachedBLEBox(size: SIMD3<Float>(0.086, 0.156, 0.02), cornerRadius: 0.008),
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
        marker.model?.mesh = cachedBLEBox(size: size, cornerRadius: 0.005)
        let coreAlpha: CGFloat = highlighted ? 1.0 : 0.92
        var core = UnlitMaterial(color: color.withAlphaComponent(coreAlpha))
        core.blending = .transparent(opacity: .init(floatLiteral: Float(coreAlpha)))
        marker.model?.materials = [core]
        if let glow = marker.children.first as? ModelEntity {
            glow.model?.mesh = cachedBLEBox(size: size + SIMD3<Float>(0.016, 0.016, 0.01), cornerRadius: 0.007)
            let glowAlpha: CGFloat = triggered ? CGFloat(0.28 + 0.35 * min(max(triggerLevel, 0), 1)) : ((isPhone || category == .phone) ? (highlighted ? 0.38 : 0.24) : 0.16)
            var mat = UnlitMaterial(color: color.withAlphaComponent(glowAlpha))
            mat.blending = .transparent(opacity: .init(floatLiteral: Float(glowAlpha)))
            glow.model?.materials = [mat]
        }
    }

    private func cachedBLEBox(size: SIMD3<Float>, cornerRadius: Float) -> MeshResource {
        let key = BLEBoxMeshKey(size: size, cornerRadius: cornerRadius)
        if let cached = bleBoxMeshes[key] { return cached }
        let mesh = MeshResource.generateBox(size: size, cornerRadius: cornerRadius)
        bleBoxMeshes[key] = mesh
        return mesh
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

    // MARK: - Live LiDAR depth-diff movement after-images

    /// Snapshot the static room from the current LiDAR mesh + live depth map.
    func relockMovementBaseline() {
        pendingBaselineLock = true
        movementBaselineLocked = false
    }

    func liveMovementContacts() -> [MovementContact] {
        let cam = cameraTransform
        let origin = SensorMath.cameraPosition(cam)
        var out: [MovementContact] = []
        out.reserveCapacity(movementGhosts.count)
        for ghost in movementGhosts {
            let p = ghost.entity.position
            guard p.x.isFinite, p.y.isFinite, p.z.isFinite else { continue }
            let d = simd_distance(p, origin)
            guard d.isFinite, d > 0.05 else { continue }
            out.append(MovementContact(id: ghost.id.uuidString, position: p, distance: d, intensity: ghost.intensity))
        }
        return out
    }

    func tickMovementGhosts() {
        let now = Date()
        var kept: [MovementGhostNode] = []
        for node in movementGhosts {
            let age = max(0, now.timeIntervalSince(node.born))
            if age >= node.lifetime {
                node.entity.removeFromParent()
                continue
            }
            let remain = min(max(Float(1 - age / node.lifetime), 0), 1)
            let alpha = max(0, node.baseAlpha * remain * remain)
            applyMovementGhostOpacity(node.entity, alpha: alpha)
            kept.append(node)
        }
        movementGhosts = kept
        if movementGhostCount != movementGhosts.count {
            movementGhostCount = movementGhosts.count
        }
    }

    func clearMovementGhosts() {
        for node in movementGhosts { node.entity.removeFromParent() }
        movementGhosts.removeAll()
        movementGhostCount = 0
        previousMovementKeys.removeAll()
    }

    private func processSceneDepth(_ frame: ARFrame) {
        let shouldDetect = movementDetectionEnabled || pendingBaselineLock
        guard shouldDetect else { return }
        if !pendingBaselineLock, frame.timestamp - lastDepthDetectTime < depthDetectInterval {
            return
        }
        lastDepthDetectTime = frame.timestamp

        let sampled = sampleSceneDepthPoints(frame)
        if pendingBaselineLock || (movementDetectionEnabled && !movementBaselineLocked) {
            captureMovementBaseline(depthPoints: sampled)
            if movementBaselineLocked {
                pendingBaselineLock = false
            }
            previousMovementKeys.removeAll()
            lastDetectCameraPosition = SensorMath.cameraPosition(frame.camera.transform)
            lastDetectCameraYaw = SensorMath.cameraYaw(frame.camera.transform)
            return
        }

        guard movementDetectionEnabled, movementBaselineLocked else { return }
        detectMovement(from: sampled, camera: frame.camera.transform)
    }

    private func captureMovementBaseline(depthPoints: [SIMD3<Float>]) {
        baselineVoxels.removeAll(keepingCapacity: true)
        for (_, points) in meshBaselineSamples {
            for point in points {
                insertBaselineVoxel(point)
            }
        }
        if let sessionAnchors = arView.session.currentFrame?.anchors {
            for anchor in sessionAnchors {
                guard let mesh = anchor as? ARMeshAnchor else { continue }
                let points = LiDARMeshGeometry.sampledWorldPositions(from: mesh, step: 5)
                meshBaselineSamples[mesh.identifier] = points
                for point in points {
                    insertBaselineVoxel(point)
                }
            }
        }
        for point in depthPoints {
            insertBaselineVoxel(point)
        }
        movementBaselineVoxelCount = baselineVoxels.count
        movementBaselineLocked = !baselineVoxels.isEmpty
    }

    private func ingestMeshBaseline(_ anchor: ARMeshAnchor) {
        guard movementDetectionEnabled || pendingBaselineLock || movementBaselineLocked else { return }
        let points = meshBaselineSamples[anchor.identifier] ?? LiDARMeshGeometry.sampledWorldPositions(from: anchor, step: 5)
        for point in points {
            insertBaselineVoxel(point)
        }
        if !baselineVoxels.isEmpty {
            movementBaselineLocked = true
            movementBaselineVoxelCount = baselineVoxels.count
        }
    }

    private func insertBaselineVoxel(_ point: SIMD3<Float>) {
        guard point.x.isFinite, point.y.isFinite, point.z.isFinite else { return }
        guard baselineVoxels.count < maxBaselineVoxels else { return }
        let key = VoxelKey(point, cell: voxelCellMeters)
        if baselineVoxels[key] == nil {
            baselineVoxels[key] = point
        }
    }

    private func clearMovementBaseline() {
        baselineVoxels.removeAll()
        previousMovementKeys.removeAll()
        pendingBaselineLock = false
        movementBaselineLocked = false
        movementBaselineVoxelCount = 0
        lastDetectCameraPosition = nil
        lastDetectCameraYaw = nil
    }

    private func detectMovement(from points: [SIMD3<Float>], camera: simd_float4x4) {
        let origin = SensorMath.cameraPosition(camera)
        guard origin.x.isFinite, origin.y.isFinite, origin.z.isFinite else { return }

        let yaw = SensorMath.cameraYaw(camera)
        var jitter = false
        if let lastPos = lastDetectCameraPosition {
            let moved = simd_distance(lastPos, origin)
            if moved.isFinite, moved > 0.09 { jitter = true }
        }
        if let lastYaw = lastDetectCameraYaw {
            let dyaw = abs(SensorMath.wrapAngle(yaw - lastYaw))
            if dyaw.isFinite, dyaw > 0.14 { jitter = true }
        }
        lastDetectCameraPosition = origin
        lastDetectCameraYaw = yaw
        if jitter {
            previousMovementKeys.removeAll()
            return
        }

        var movedPoints: [SIMD3<Float>] = []
        var movedKeys: Set<VoxelKey> = []
        movedPoints.reserveCapacity(32)

        for point in points {
            let range = simd_distance(point, origin)
            guard range.isFinite, range >= minMovementRangeMeters, range <= 6.5 else { continue }
            if isNearBaseline(point) { continue }
            // Only treat a live hit as movement when it sits closer than the static room
            // along the same view ray. Unscanned walls in a new room must not ghost.
            guard isCloserThanBaseline(point, origin: origin) else { continue }
            let key = VoxelKey(point, cell: voxelCellMeters)
            movedKeys.insert(key)
            if hasRecentMovementNeighbor(key) {
                movedPoints.append(point)
            }
        }

        previousMovementKeys = movedKeys
        guard !movedPoints.isEmpty else { return }

        let clusters = clusterMovementPoints(movedPoints)
        for cluster in clusters {
            spawnMovementGhost(at: cluster.center, intensity: cluster.intensity)
        }
        tickMovementGhosts()
    }

    private func hasRecentMovementNeighbor(_ key: VoxelKey) -> Bool {
        for dx in -1...1 {
            for dy in -1...1 {
                for dz in -1...1 {
                    let neighbor = VoxelKey(x: key.x + Int32(dx), y: key.y + Int32(dy), z: key.z + Int32(dz))
                    if previousMovementKeys.contains(neighbor) { return true }
                }
            }
        }
        return false
    }

    private func isNearBaseline(_ point: SIMD3<Float>) -> Bool {
        nearestBaselinePoint(to: point) != nil
    }

    private func nearestBaselinePoint(to point: SIMD3<Float>) -> SIMD3<Float>? {
        let key = VoxelKey(point, cell: voxelCellMeters)
        var best: SIMD3<Float>? = nil
        var bestDist = movementDeltaMeters
        for dx in -2...2 {
            for dy in -2...2 {
                for dz in -2...2 {
                    let neighbor = VoxelKey(x: key.x + Int32(dx), y: key.y + Int32(dy), z: key.z + Int32(dz))
                    guard let stored = baselineVoxels[neighbor] else { continue }
                    let d = simd_distance(stored, point)
                    if d.isFinite, d < bestDist {
                        bestDist = d
                        best = stored
                    }
                }
            }
        }
        return best
    }

    /// True when the live point sits at least 0.18 m closer to the camera than the nearest
    /// static-room voxel along a similar viewing direction.
    private func isCloserThanBaseline(_ point: SIMD3<Float>, origin: SIMD3<Float>) -> Bool {
        let liveRange = simd_distance(point, origin)
        guard liveRange.isFinite else { return false }
        let dir = point - origin
        let len = simd_length(dir)
        guard len > 1e-4 else { return false }
        let ray = dir / len
        var nearestAlongRay: Float = .greatestFiniteMagnitude
        // Probe a few voxels along the camera ray behind the live hit.
        var t = liveRange + movementDeltaMeters
        while t <= min(liveRange + 1.6, 6.5) {
            let probe = origin + ray * t
            if let hit = nearestBaselinePoint(to: probe) {
                let hitRange = simd_distance(hit, origin)
                if hitRange.isFinite, hitRange < nearestAlongRay {
                    nearestAlongRay = hitRange
                }
            }
            t += voxelCellMeters
        }
        guard nearestAlongRay.isFinite, nearestAlongRay < .greatestFiniteMagnitude else { return false }
        return nearestAlongRay - liveRange >= movementDeltaMeters
    }

    private func clusterMovementPoints(_ points: [SIMD3<Float>]) -> [(center: SIMD3<Float>, intensity: Float)] {
        var remaining = points
        var clusters: [(center: SIMD3<Float>, intensity: Float)] = []
        while let seed = remaining.first {
            remaining.removeFirst()
            var members = [seed]
            var i = 0
            while i < remaining.count {
                if simd_distance(remaining[i], seed) <= 0.24 {
                    members.append(remaining.remove(at: i))
                } else {
                    i += 1
                }
            }
            guard members.count >= 2 else { continue }
            var sum = SIMD3<Float>(repeating: 0)
            for m in members { sum += m }
            let center = sum / Float(members.count)
            guard center.x.isFinite, center.y.isFinite, center.z.isFinite else { continue }
            if movementGhosts.contains(where: { simd_distance($0.entity.position, center) < 0.16 && Date().timeIntervalSince($0.born) < 0.45 }) {
                continue
            }
            let intensity = min(max(Float(members.count) / 10.0, 0.35), 1)
            clusters.append((center, intensity))
            if clusters.count >= 6 { break }
        }
        return clusters
    }

    private func spawnMovementGhost(at position: SIMD3<Float>, intensity: Float) {
        guard position.x.isFinite, position.y.isFinite, position.z.isFinite else { return }
        let strength = min(max(intensity, 0.3), 1)
        let radius: Float = 0.038 + 0.018 * strength
        let alpha: Float = 0.42 + 0.22 * strength
        let color = UIColor(red: 0.78, green: 0.96, blue: 1.0, alpha: CGFloat(alpha))
        var core = UnlitMaterial(color: color)
        core.blending = .transparent(opacity: .init(floatLiteral: alpha))
        let node = ModelEntity(mesh: MeshResource.generateSphere(radius: radius), materials: [core])
        node.name = "rp-ghost"
        node.position = position

        let haloAlpha = alpha * 0.38
        var halo = UnlitMaterial(color: UIColor(red: 0.55, green: 0.90, blue: 1.0, alpha: CGFloat(haloAlpha)))
        halo.blending = .transparent(opacity: .init(floatLiteral: haloAlpha))
        let glow = ModelEntity(mesh: MeshResource.generateSphere(radius: radius * 1.85), materials: [halo])
        glow.name = "rp-ghost"
        node.addChild(glow)

        baroAnchor.addChild(node)
        movementGhosts.append(MovementGhostNode(id: UUID(), entity: node, born: Date(), lifetime: 3.0, baseAlpha: alpha, intensity: strength))
        if movementGhosts.count > maxMovementGhosts {
            movementGhosts.removeFirst().entity.removeFromParent()
        }
        movementGhostCount = movementGhosts.count
    }

    private func applyMovementGhostOpacity(_ entity: ModelEntity, alpha: Float) {
        let a = min(max(alpha, 0), 1)
        var core = UnlitMaterial(color: UIColor(red: 0.78, green: 0.96, blue: 1.0, alpha: CGFloat(a)))
        core.blending = .transparent(opacity: .init(floatLiteral: a))
        entity.model?.materials = [core]
        if let glow = entity.children.first as? ModelEntity {
            let h = a * 0.38
            var halo = UnlitMaterial(color: UIColor(red: 0.55, green: 0.90, blue: 1.0, alpha: CGFloat(h)))
            halo.blending = .transparent(opacity: .init(floatLiteral: h))
            glow.model?.materials = [halo]
        }
    }

    private func sampleSceneDepthPoints(_ frame: ARFrame) -> [SIMD3<Float>] {
        guard let sceneDepth = frame.sceneDepth else { return [] }
        let depthMap = sceneDepth.depthMap
        let confidenceMap = sceneDepth.confidenceMap

        let depthLock = CVPixelBufferLockBaseAddress(depthMap, .readOnly)
        guard depthLock == kCVReturnSuccess else { return [] }
        defer { CVPixelBufferUnlockBaseAddress(depthMap, .readOnly) }

        var confidenceLocked = false
        if let confidenceMap {
            let cLock = CVPixelBufferLockBaseAddress(confidenceMap, .readOnly)
            confidenceLocked = (cLock == kCVReturnSuccess)
        }
        defer {
            if confidenceLocked, let confidenceMap {
                CVPixelBufferUnlockBaseAddress(confidenceMap, .readOnly)
            }
        }

        guard CVPixelBufferGetPixelFormatType(depthMap) == kCVPixelFormatType_DepthFloat32,
              let depthBase = CVPixelBufferGetBaseAddress(depthMap) else { return [] }

        let width = CVPixelBufferGetWidth(depthMap)
        let height = CVPixelBufferGetHeight(depthMap)
        let depthBytesPerRow = CVPixelBufferGetBytesPerRow(depthMap)
        guard width > 8, height > 8, depthBytesPerRow >= width * MemoryLayout<Float32>.size else { return [] }

        var confidenceBase: UnsafeMutableRawPointer? = nil
        var confidenceBytesPerRow = 0
        var confidenceWidth = 0
        var confidenceHeight = 0
        if confidenceLocked, let confidenceMap, let cBase = CVPixelBufferGetBaseAddress(confidenceMap) {
            confidenceBase = cBase
            confidenceBytesPerRow = CVPixelBufferGetBytesPerRow(confidenceMap)
            confidenceWidth = CVPixelBufferGetWidth(confidenceMap)
            confidenceHeight = CVPixelBufferGetHeight(confidenceMap)
        }

        let imageRes = frame.camera.imageResolution
        guard imageRes.width > 1, imageRes.height > 1 else { return [] }
        let intrinsics = frame.camera.intrinsics
        let sx = Float(width) / Float(imageRes.width)
        let sy = Float(height) / Float(imageRes.height)
        let fx = intrinsics.columns.0.x * sx
        let fy = intrinsics.columns.1.y * sy
        let cx = intrinsics.columns.2.x * sx
        let cy = intrinsics.columns.2.y * sy
        guard fx.isFinite, fy.isFinite, cx.isFinite, cy.isFinite, abs(fx) > 1e-3, abs(fy) > 1e-3 else { return [] }

        let cam = frame.camera.transform
        let step = 7
        var points: [SIMD3<Float>] = []
        points.reserveCapacity((width / step) * (height / step))

        var v = step / 2
        while v < height {
            let depthRow = depthBase.advanced(by: v * depthBytesPerRow).assumingMemoryBound(to: Float32.self)
            var u = step / 2
            while u < width {
                let depth = Float(depthRow[u])
                if depth.isFinite, depth >= minMovementRangeMeters, depth <= 6.5 {
                    var confident = confidenceMap == nil
                    if confidenceMap != nil {
                        confident = false
                        if let confidenceBase, confidenceWidth > 0, confidenceHeight > 0, confidenceBytesPerRow >= confidenceWidth {
                            let cu = min(max(u * confidenceWidth / max(width, 1), 0), confidenceWidth - 1)
                            let cv = min(max(v * confidenceHeight / max(height, 1), 0), confidenceHeight - 1)
                            let cRow = confidenceBase.advanced(by: cv * confidenceBytesPerRow).assumingMemoryBound(to: UInt8.self)
                            // ARConfidenceLevel: 0 low, 1 medium, 2 high.
                            confident = cRow[cu] >= 2
                        }
                    }
                    if confident {
                        let x = (Float(u) - cx) * depth / fx
                        let y = (Float(v) - cy) * depth / fy
                        let local = SIMD4<Float>(x, -y, -depth, 1)
                        let world = cam * local
                        if world.x.isFinite, world.y.isFinite, world.z.isFinite {
                            points.append(SIMD3<Float>(world.x, world.y, world.z))
                        }
                    }
                }
                u += step
            }
            v += step
        }
        return points
    }
}

struct MovementContact {
    let id: String
    let position: SIMD3<Float>
    let distance: Float
    let intensity: Float
}

private struct MovementGhostNode {
    let id: UUID
    let entity: ModelEntity
    let born: Date
    let lifetime: TimeInterval
    let baseAlpha: Float
    let intensity: Float
}

private struct VoxelKey: Hashable {
    let x: Int32
    let y: Int32
    let z: Int32

    init(x: Int32, y: Int32, z: Int32) {
        self.x = x
        self.y = y
        self.z = z
    }

    init(_ point: SIMD3<Float>, cell: Float) {
        let c = max(cell, 0.04)
        x = Self.quantize(point.x, cell: c)
        y = Self.quantize(point.y, cell: c)
        z = Self.quantize(point.z, cell: c)
    }

    private static func quantize(_ value: Float, cell: Float) -> Int32 {
        guard value.isFinite else { return 0 }
        let q = (value / cell).rounded()
        if q >= Float(Int32.max) { return Int32.max }
        if q <= Float(Int32.min) { return Int32.min }
        return Int32(q)
    }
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

private struct BLEMarkerStyleKey: Equatable {
    let kind: TargetKind
    let highlighted: Bool
    let isPhone: Bool
    let category: DeviceCategory
    let triggered: Bool
    let triggerBucket: Int
}

private struct BLEBoxMeshKey: Hashable {
    let sx: Int
    let sy: Int
    let sz: Int
    let radius: Int

    init(size: SIMD3<Float>, cornerRadius: Float) {
        sx = Int((size.x * 1000).rounded())
        sy = Int((size.y * 1000).rounded())
        sz = Int((size.z * 1000).rounded())
        radius = Int((cornerRadius * 1000).rounded())
    }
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
