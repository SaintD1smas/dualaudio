import Foundation

// Whether the Mac mini takes part. The receiver answers each of the sender's once-a-second hellos with "DAUR" and one
// byte: 1 it plays, 0 it does not (another output chosen there, switched off there, a call there). While it does not,
// or its answers stop, the MacBook plays for itself: the delay that lines it up with the mini would only be a delay.

struct MiniPresence {
    var lostAfter = 5.0             // seconds without an answer: the mini is gone
    private(set) var present = true
    private(set) var heard = false  // no answer ever: they may be blocked, so nothing is concluded from their absence
    private var lastAnswer: Double
    private var against = 0         // answers in a row that say otherwise than `present`

    init(now: Double) { lastAnswer = now }

    /// An answer from the receiver. Two in a row must differ before it counts. Returns true when `present` changed.
    mutating func answer(playing: Bool, now: Double) -> Bool {
        heard = true
        lastAnswer = now
        guard playing != present else {
            against = 0
            return false
        }
        against += 1
        guard against >= 2 else { return false }
        present = playing
        against = 0
        return true
    }

    /// Once a second. Returns true when `present` changed.
    mutating func tick(now: Double) -> Bool {
        guard present, heard, now - lastAnswer > lostAfter else { return false }
        present = false
        against = 0
        return true
    }

    /// The Mac was asleep: the old answer says nothing about now
    mutating func woke(now: Double) { lastAnswer = now }

    /// Seconds since the last answer, 0 when there never was one
    func silent(now: Double) -> Double { heard ? now - lastAnswer : 0 }
}
