import Foundation

/// Decides when the sender should be capturing at all.
///
/// Any capture of system audio is "audio input" to macOS, and meeting detectors (Granola, break reminders and the
/// like) take a process with live audio input for a call. So the capture runs only while some other process is
/// playing sound, and stops after `holdSeconds` of quiet. It restarts at once when sound begins.
struct CaptureGate {
    let holdSeconds: Double
    private(set) var capturing: Bool
    private var lastSound: Double

    init(holdSeconds: Double = 4, capturing: Bool = true, now: Double = 0) {
        self.holdSeconds = holdSeconds
        self.capturing = capturing
        lastSound = now
    }

    /// `playing`: some process other than the sender and Screen Sharing has audio output running.
    /// Returns true when the capture has to be switched on or off.
    mutating func update(playing: Bool, now: Double) -> Bool {
        if playing {
            lastSound = now
            if !capturing {
                capturing = true
                return true
            }
        } else if capturing && now - lastSound >= holdSeconds {
            capturing = false
            return true
        }
        return false
    }
}
