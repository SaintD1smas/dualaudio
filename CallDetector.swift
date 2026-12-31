import Foundation

// Tells a call from other audio use, so DualAudio can step aside while one is going on.
//
// A call is an app that has its microphone and its sound output running at the same time (a browser in Google Meet,
// Zoom, FaceTime). Dictation is input only and music is output only, so neither counts.
//
// Why step aside: the call's own echo canceller only knows what the MacBook plays. The Mac mini plays the friend's
// voice too, 150 ms or more later, the microphone hears it, and the friend gets it back as an echo. The MacBook's
// own copy of the voice goes through the capture and arrives 166 ms late, which a conversation feels. Levelling and
// limiting reshape a voice. With the capture off, the system plays the call itself, as it would without DualAudio.

struct CallDetector {
    var enterAfter = 1.5        // seconds the signature must hold before DualAudio steps aside
    var leaveAfter = 15.0       // seconds without a caller's microphone before it returns (a muted call may close it)
    var leaveAfterHeard = 180.0 // the same while the caller's output still runs: muted, and the other side talking
    private(set) var active = false
    private var seenSince: Double?
    private var lastSeen = -Double.infinity

    /// `sees`: some app has input and output running at this moment.
    /// `micStillOpen`: an app that was seen in a call still has its microphone open.
    /// Returns true when `active` changed.
    mutating func update(sees: Bool, micStillOpen: Bool, stillPlaying: Bool = false, now: Double) -> Bool {
        if !active {
            guard sees else {
                seenSince = nil
                return false
            }
            let since = seenSince ?? now
            seenSince = since
            guard now - since >= enterAfter else { return false }
            active = true
            lastSeen = now
            return true
        }
        if sees || micStillOpen {
            lastSeen = now
            return false
        }
        guard now - lastSeen >= (stillPlaying ? leaveAfterHeard : leaveAfter) else { return false }
        active = false
        seenSince = nil
        return true
    }
}

/// Apps that open the microphone and a sound output without being a call: dictation (Handy) and the meeting
/// recorder (Granola), which listens next to a call but is not one.
func isNotACallApp(bundle: String) -> Bool {
    let b = bundle.lowercased()
    return b.contains("handy") || b.contains("granola")
}
