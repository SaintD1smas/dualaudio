import Foundation

// Notices a capture tap that no longer works, and asks for a fresh one.
//
// The tap mutes what it reads, so a tap that reads silence makes the whole Mac silent (seen once: 70 minutes of
// -120 dB while Spotify played). Two failures are told apart:
//   stalled: the capture callback stopped arriving (the aggregate device under the tap died, for instance after sleep)
//   deaf:    the callbacks arrive, but a new sound that should be in them never comes
//
// Silence is not evidence by itself: music is paused, a video ends, a browser keeps its output open for hours.
// So a tap that has delivered sound once is proven alive, and the silence after it is only a pause. Only a tap that
// has not yet delivered anything is suspected, while an app that started playing recently should be heard. A rebuild
// that changes nothing (an app that opened its output and plays nothing) makes the next one wait twice as long, and
// after two of them the watchdog stops until sound is heard or another app starts playing. Measured on this Mac
// before this rule: 57 rebuilds in 2.7 hours, each one a gap in the stream that the Mac mini counted as a glitch.
struct CaptureWatchdog {
    enum Reason { case deaf, stalled }
    enum Outcome { case recovered, stillSilent }

    var silentAfter = 8.0          // seconds of silence, with an app playing, before a new tap is made
    var stallAfter = 2.5           // seconds without a single captured frame while the capture runs
    var checkWindow = 10.0         // seconds after a deaf rebuild in which sound must come back to call it a cure
    var firstWait = 30.0           // pause before the second deaf rebuild; it doubles while they change nothing
    var longestWait = 600.0
    var giveUpAfter = 2            // futile deaf rebuilds in a row, then wait for sound or a newly started app

    private(set) var proven = false     // this tap has delivered sound: silence from now on is a pause
    private var silentSince: Double?
    private var capturingSince: Double?
    private var lastFrames: Int64 = -1
    private var framesMovedAt = 0.0
    private var lastDeafRebuild = -Double.infinity
    private var lastStallRebuild = -Double.infinity
    private var wait = 0.0
    private var nextWait = 30.0
    private var futile = 0
    private var gaveUp = false
    private var checkingSince: Double?
    private var lastUpdate = -Double.infinity

    /// `capturing`: the capture is awake. `expectSound`: an app that started playing recently has its output
    /// running and nothing else explains a silence (no call, no other output device, no test sound).
    /// `heard`: audio above the noise floor arrived since the last look. `frames`: frames captured so far.
    /// A returned reason means: make a new tap now (the caller then reports it back with `tapReplaced`).
    mutating func update(capturing: Bool, expectSound: Bool, heard: Bool, frames: Int64, now: Double)
        -> (reason: Reason?, outcome: Outcome?) {
        var outcome: Outcome?

        // The Mac slept, or this process was stopped for a while: the time that passed says nothing about the tap
        if now - lastUpdate > 2 {
            silentSince = nil
            capturingSince = capturing ? now : nil
            framesMovedAt = now
            lastFrames = -1
            if checkingSince != nil { checkingSince = now }
        }
        lastUpdate = now

        if heard {
            proven = true
            futile = 0
            gaveUp = false
            nextWait = firstWait
            wait = 0
            silentSince = nil
            if checkingSince != nil {
                outcome = .recovered
                checkingSince = nil
            }
        } else if let since = checkingSince, now - since >= checkWindow {
            checkingSince = nil
            futile += 1
            if futile >= giveUpAfter { gaveUp = true }
            outcome = .stillSilent
        }

        guard capturing else {
            capturingSince = nil
            silentSince = nil
            lastFrames = -1
            return (nil, outcome)
        }
        let since = capturingSince ?? now
        capturingSince = since

        // Stalled: no frame at all
        if frames != lastFrames {
            lastFrames = frames
            framesMovedAt = now
        }
        if now - max(framesMovedAt, since) >= stallAfter, now - lastStallRebuild >= 10 {
            lastStallRebuild = now
            return (.stalled, outcome)
        }

        // Deaf: unproven tap, an app should be heard, nothing arrives
        guard expectSound, !proven, !gaveUp, !heard else {
            if !expectSound || heard { silentSince = nil }
            return (nil, outcome)
        }
        let from = silentSince ?? now
        silentSince = from
        guard now - from >= silentAfter, now - lastDeafRebuild >= wait else { return (nil, outcome) }
        lastDeafRebuild = now
        wait = nextWait
        nextWait = min(nextWait * 2, longestWait)
        silentSince = nil
        checkingSince = now
        return (.deaf, outcome)
    }

    /// The caller has replaced the tap (for any reason, a wake from sleep included): nothing is proven about the new one
    mutating func tapReplaced(now: Double) {
        proven = false
        silentSince = nil
        capturingSince = now
        lastFrames = -1
        framesMovedAt = now
        lastStallRebuild = now
    }

    /// A newly started app is new evidence that sound should come: a watchdog that gave up tries again
    mutating func newAppPlaying() {
        gaveUp = false
    }
}
