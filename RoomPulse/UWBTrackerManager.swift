import Foundation
import MultipeerConnectivity
import NearbyInteraction
import ARKit
import simd
import UIKit

/// Exact 3D through-wall lock between two iPhones running RoomPulse.
/// MultipeerConnectivity auto-discovers the other phone (no manual pairing), exchanges
/// NIDiscoveryTokens, then NearbyInteraction (UWB) streams distance + direction.
final class UWBTrackerManager: NSObject, ObservableObject {

    struct PeerLock: Identifiable {
        let id: String          // MCPeerID display name + hash
        var peerName: String
        var distance: Float?
        var direction: SIMD3<Float>?
        var worldPosition: SIMD3<Float>?
        var lastUpdate: Date
    }

    @Published private(set) var locks: [PeerLock] = []
    @Published private(set) var statusText: String = "Idle"
    @Published private(set) var connectedPeers: [String] = []
    @Published private(set) var beFoundEnabled: Bool = false
    @Published var enabled: Bool = true {
        didSet { enabled ? start() : stop() }
    }

    /// Fired on the lost phone when the finder sends a Ping over MultipeerConnectivity.
    var onFinderPing: (() -> Void)?

    static let serviceType = "roompulse-uwb"
    static let finderPingPayload = Data("RP-FINDER-PING-v1".utf8)

    private let myPeerID = MCPeerID(displayName: UWBTrackerManager.makeName())
    private var session: MCSession?
    private var advertiser: MCNearbyServiceAdvertiser?
    private var browser: MCNearbyServiceBrowser?

    /// One NISession per connected peer.
    private var niSessions: [MCPeerID: NISession] = [:]
    private var peerForNI: [ObjectIdentifier: MCPeerID] = [:]
    private var lockStore: [MCPeerID: PeerLock] = [:]
    private var invited: Set<MCPeerID> = []

    private weak var arSession: ARSession?
    private var started = false

    let supportsUWB: Bool = NISession.deviceCapabilities.supportsPreciseDistanceMeasurement
    let supportsDirection: Bool = NISession.deviceCapabilities.supportsDirectionMeasurement
    let supportsCameraAssistance: Bool = NISession.deviceCapabilities.supportsCameraAssistance

    private static func makeName() -> String {
        let base = UIDevice.current.name
        let suffix = String(UUID().uuidString.prefix(4))
        let trimmed = String(base.prefix(40))
        return "\(trimmed)-\(suffix)"
    }

    func attach(arSession: ARSession) {
        self.arSession = arSession
        // Hand the shared AR session to any NI sessions already running with camera assistance.
        if supportsCameraAssistance {
            for (_, ni) in niSessions { ni.setARSession(arSession) }
        }
    }

    func start() {
        guard enabled else { return }
        guard supportsUWB else {
            statusText = "UWB not supported on this device"
            return
        }
        guard !started else { return }
        started = true

        let s = MCSession(peer: myPeerID, securityIdentity: nil, encryptionPreference: .required)
        s.delegate = self
        session = s

        let a = MCNearbyServiceAdvertiser(peer: myPeerID, discoveryInfo: advertiserInfo(), serviceType: Self.serviceType)
        a.delegate = self
        advertiser = a
        a.startAdvertisingPeer()

        let b = MCNearbyServiceBrowser(peer: myPeerID, serviceType: Self.serviceType)
        b.delegate = self
        browser = b
        b.startBrowsingForPeers()

        statusText = "Searching for RoomPulse phones"
    }

    func stop() {
        guard started else { return }
        started = false
        advertiser?.stopAdvertisingPeer()
        browser?.stopBrowsingForPeers()
        session?.disconnect()
        for (_, ni) in niSessions { ni.invalidate() }
        niSessions.removeAll()
        peerForNI.removeAll()
        lockStore.removeAll()
        invited.removeAll()
        advertiser = nil
        browser = nil
        session = nil
        publish()
        statusText = "Off"
    }

    /// Lost-phone mode: keep advertising so a finder on the same Wi-Fi can pair and ping.
    func setBeFound(_ on: Bool) {
        beFoundEnabled = on
        guard started else { return }
        advertiser?.stopAdvertisingPeer()
        let a = MCNearbyServiceAdvertiser(peer: myPeerID, discoveryInfo: advertiserInfo(), serviceType: Self.serviceType)
        a.delegate = self
        advertiser = a
        a.startAdvertisingPeer()
        statusText = on ? "Be Found · waiting for finder" : statusText
    }

    /// Finder → lost phone. Uses the live Multipeer session after Bonjour pairing.
    func sendFinderPing() {
        guard let session, !session.connectedPeers.isEmpty else {
            statusText = "Ping · no RoomPulse peer yet"
            return
        }
        do {
            try session.send(Self.finderPingPayload, toPeers: session.connectedPeers, with: .reliable)
            statusText = "Finder ping sent"
        } catch {
            statusText = "Ping failed"
        }
    }

    private func advertiserInfo() -> [String: String] {
        ["beFound": beFoundEnabled ? "1" : "0"]
    }

    // MARK: - Token exchange

    /// Each NISession has its own discovery token, so the token we share must come from the
    /// same NISession that will run with that peer.
    private func niSession(for peer: MCPeerID) -> NISession {
        if let existing = niSessions[peer] { return existing }
        let ni = NISession()
        ni.delegate = self
        ni.delegateQueue = .main
        niSessions[peer] = ni
        peerForNI[ObjectIdentifier(ni)] = peer
        return ni
    }

    private func sendToken(to peer: MCPeerID) {
        guard let session = session, let token = niSession(for: peer).discoveryToken else { return }
        do {
            let data = try NSKeyedArchiver.archivedData(withRootObject: token, requiringSecureCoding: true)
            try session.send(data, toPeers: [peer], with: .reliable)
        } catch {
            statusText = "Token send failed"
        }
    }

    private func startNI(with peer: MCPeerID, token: NIDiscoveryToken) {
        // Use the session whose token we already shared with this peer (create if needed).
        let ni = niSession(for: peer)

        let config = NINearbyPeerConfiguration(peerToken: token)
        let useCamera = supportsCameraAssistance && arSession != nil
        if useCamera {
            config.isCameraAssistanceEnabled = true
            if let ar = arSession { ni.setARSession(ar) }
        }
        ni.run(config)

        lockStore[peer] = PeerLock(id: peer.displayName, peerName: peer.displayName,
                                   distance: nil, direction: nil, worldPosition: nil, lastUpdate: Date())
        statusText = "UWB session starting with \(peer.displayName)"
        publish()
    }

    // MARK: - World placement

    /// Latest camera transform, used to convert relative UWB direction into world coordinates.
    var cameraTransform: simd_float4x4 = matrix_identity_float4x4

    private func worldPosition(for object: NINearbyObject, session ni: NISession) -> SIMD3<Float>? {
        if supportsCameraAssistance, let t = ni.worldTransform(for: object) {
            let p = SIMD3<Float>(t.columns.3.x, t.columns.3.y, t.columns.3.z)
            if p.x.isFinite && p.y.isFinite && p.z.isFinite && simd_length(p) < 10000 {
                return p
            }
        }
        guard let d = object.distance else { return nil }
        let cam = cameraTransform
        let origin = SensorMath.cameraPosition(cam)
        if let dir = object.direction {
            // NI device frame (portrait): +x right, +y up, -z away from the user (forward through the back camera).
            // ARKit camera frame matches: +x right, +y up, -z forward.
            let local = simd_normalize(dir) * d
            let w = cam * SIMD4<Float>(local.x, local.y, local.z, 1)
            return SIMD3<Float>(w.x, w.y, w.z)
        }
        // Distance only: place straight ahead along the camera heading.
        let yaw = SensorMath.cameraYaw(cam)
        return origin + SensorMath.direction(forYaw: yaw) * d
    }

    private func publish() {
        locks = lockStore.values.sorted { ($0.distance ?? 999) < ($1.distance ?? 999) }
        connectedPeers = session?.connectedPeers.map { $0.displayName } ?? []
    }

    func targets() -> [SensorTarget] {
        guard enabled else { return [] }
        return locks.compactMap { l in
            guard let d = l.distance else { return nil }
            var yaw: Float? = nil
            if let p = l.worldPosition {
                yaw = atan2(p.x - cameraTransform.columns.3.x, -(p.z - cameraTransform.columns.3.z))
            }
            return SensorTarget(id: "uwb-" + l.id,
                                kind: .uwb,
                                label: l.peerName,
                                distance: d,
                                worldYaw: yaw,
                                worldPosition: l.worldPosition,
                                relativeDirection: l.direction,
                                rssi: nil,
                                lastSeen: l.lastUpdate,
                                isApple: true,
                                isPhoneDevice: true,
                                isMapped: l.worldPosition != nil)
        }
    }
}

// MARK: - MCSessionDelegate

extension UWBTrackerManager: MCSessionDelegate {
    func session(_ session: MCSession, peer peerID: MCPeerID, didChange state: MCSessionState) {
        DispatchQueue.main.async {
            switch state {
            case .connected:
                self.statusText = "Connected to \(peerID.displayName)"
                self.sendToken(to: peerID)
            case .connecting:
                self.statusText = "Connecting to \(peerID.displayName)"
            case .notConnected:
                self.statusText = "Lost \(peerID.displayName)"
                if let ni = self.niSessions.removeValue(forKey: peerID) {
                    ni.invalidate()
                    self.peerForNI.removeValue(forKey: ObjectIdentifier(ni))
                }
                self.lockStore.removeValue(forKey: peerID)
                self.invited.remove(peerID)
            @unknown default:
                break
            }
            self.publish()
        }
    }

    func session(_ session: MCSession, didReceive data: Data, fromPeer peerID: MCPeerID) {
        if data == Self.finderPingPayload {
            DispatchQueue.main.async {
                self.statusText = "Finder ping from \(peerID.displayName)"
                self.onFinderPing?()
            }
            return
        }
        guard let token = try? NSKeyedUnarchiver.unarchivedObject(ofClass: NIDiscoveryToken.self, from: data) else { return }
        DispatchQueue.main.async {
            self.startNI(with: peerID, token: token)
        }
    }

    func session(_ session: MCSession, didReceive stream: InputStream, withName streamName: String, fromPeer peerID: MCPeerID) {}

    func session(_ session: MCSession, didStartReceivingResourceWithName resourceName: String, fromPeer peerID: MCPeerID, with progress: Progress) {}

    func session(_ session: MCSession, didFinishReceivingResourceWithName resourceName: String, fromPeer peerID: MCPeerID, at localURL: URL?, withError error: Error?) {}
}

// MARK: - Advertiser / Browser

extension UWBTrackerManager: MCNearbyServiceAdvertiserDelegate {
    func advertiser(_ advertiser: MCNearbyServiceAdvertiser,
                    didReceiveInvitationFromPeer peerID: MCPeerID,
                    withContext context: Data?,
                    invitationHandler: @escaping (Bool, MCSession?) -> Void) {
        invitationHandler(true, session)
    }

    func advertiser(_ advertiser: MCNearbyServiceAdvertiser, didNotStartAdvertisingPeer error: Error) {
        DispatchQueue.main.async { self.statusText = "Advertise failed: \(error.localizedDescription)" }
    }
}

extension UWBTrackerManager: MCNearbyServiceBrowserDelegate {
    func browser(_ browser: MCNearbyServiceBrowser, foundPeer peerID: MCPeerID, withDiscoveryInfo info: [String: String]?) {
        DispatchQueue.main.async {
            guard let session = self.session else { return }
            guard !session.connectedPeers.contains(peerID), !self.invited.contains(peerID) else { return }
            // Tie-break so both phones don't invite each other: only the "larger" name invites.
            if self.myPeerID.displayName > peerID.displayName {
                self.invited.insert(peerID)
                browser.invitePeer(peerID, to: session, withContext: nil, timeout: 20)
                self.statusText = "Found \(peerID.displayName), linking"
            }
        }
    }

    func browser(_ browser: MCNearbyServiceBrowser, lostPeer peerID: MCPeerID) {
        DispatchQueue.main.async { self.invited.remove(peerID) }
    }

    func browser(_ browser: MCNearbyServiceBrowser, didNotStartBrowsingForPeers error: Error) {
        DispatchQueue.main.async { self.statusText = "Browse failed: \(error.localizedDescription)" }
    }
}

// MARK: - NISessionDelegate

extension UWBTrackerManager: NISessionDelegate {
    func session(_ session: NISession, didUpdate nearbyObjects: [NINearbyObject]) {
        guard let peer = peerForNI[ObjectIdentifier(session)], let object = nearbyObjects.first else { return }
        var lock = lockStore[peer] ?? PeerLock(id: peer.displayName, peerName: peer.displayName,
                                               distance: nil, direction: nil, worldPosition: nil, lastUpdate: Date())
        if let d = object.distance { lock.distance = d }
        lock.direction = object.direction
        if let p = worldPosition(for: object, session: session) {
            if let old = lock.worldPosition {
                lock.worldPosition = old * 0.6 + p * 0.4
            } else {
                lock.worldPosition = p
            }
        }
        lock.lastUpdate = Date()
        lockStore[peer] = lock
        statusText = "UWB lock: \(peer.displayName)"
        publish()
    }

    func session(_ session: NISession, didRemove nearbyObjects: [NINearbyObject], reason: NINearbyObject.RemovalReason) {
        guard let peer = peerForNI[ObjectIdentifier(session)] else { return }
        if reason == .timeout, let config = session.configuration {
            session.run(config)
            statusText = "UWB timed out, retrying"
        } else {
            lockStore.removeValue(forKey: peer)
            statusText = "Peer ended UWB"
        }
        publish()
    }

    func sessionWasSuspended(_ session: NISession) {
        statusText = "UWB suspended"
    }

    func sessionSuspensionEnded(_ session: NISession) {
        if let config = session.configuration { session.run(config) }
        statusText = "UWB resumed"
    }

    func session(_ session: NISession, didInvalidateWith error: Error) {
        guard let peer = peerForNI[ObjectIdentifier(session)] else { return }
        peerForNI.removeValue(forKey: ObjectIdentifier(session))
        niSessions.removeValue(forKey: peer)
        lockStore.removeValue(forKey: peer)
        statusText = "UWB ended: \(error.localizedDescription)"
        publish()
        // Try to re-share tokens if still connected.
        if let s = self.session, s.connectedPeers.contains(peer) {
            sendToken(to: peer)
        }
    }
}
