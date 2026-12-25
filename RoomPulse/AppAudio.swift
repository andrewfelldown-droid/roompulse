import Foundation
import AVFoundation

/// Single mute gate for every RoomPulse sound. Starts muted so launch is silent.
enum AppAudio {
    static var muted: Bool = true

    static func setMuted(_ muted: Bool) {
        self.muted = muted
        if muted {
            BLEProximityPingSound.shared.stop()
            HeartbeatSound.shared.stop()
            FriendPingSound.shared.stop()
        }
    }
}
