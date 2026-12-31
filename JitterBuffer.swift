import Darwin
import Foundation

// Sample-indexed jitter buffer shared by DualAudioSender and DualAudioReceiver.
// Writers pass absolute frame indices, so packets may arrive late or out of order.
// Missing frames read as silence. Clock drift is corrected by brief, gentle resampling only when
// the fill leaves a dead band around the target; after a network stall, stale queued audio is
// skipped to restore synchronization.

final class JitterBuffer {
    private let capacity = 96_000                 // frames, 2 s at 48 kHz
    private var samples: [Float]                  // interleaved stereo
    private var target: Double                    // wanted fill in frames
    private var writeEnd: Int64 = 0               // index after the newest written frame
    private var firstIndex: Int64 = -1
    private var readPos: Double = 0               // absolute, fractional
    private var started = false
    private var primed = false
    private var slew = 0.0                        // 0 = play as is, else the read-rate offset while correcting drift
    private var slewLeft = 0.0                    // frames of fill error the running correction still has to take out
    // How full the buffer was at each read of the last few seconds, in half-milliseconds (see measureFill)
    private var fillCounts = [Int32](repeating: 0, count: 4_000)
    private var fillReads = 0
    private var fillFrames = 0
    private let fillWindow = 4 * 48_000
    private let deadBand = 3.0 * 48               // frames of fill error tolerated before correcting
    private var lock = os_unfair_lock_s()
    // A cut to silence or a start from it is a step in the waveform, which is heard as a click. So the sound is
    // faded out over 2 ms when the buffer runs dry and faded in over 2 ms when it resumes.
    private let fadeFrames = 96
    private var fadeInLeft = 0                    // frames of the fade-in still to play
    private var tailLeft = 0                      // frames of the fade-out still to play
    private var tailL: Float = 0                  // the last sound played, which the fade-out decays from
    private var tailR: Float = 0
    private var lastL: Float = 0
    private var lastR: Float = 0

    private var underruns = 0
    private var starving = false                 // the buffer ran dry and has not been refilled yet
    private var dryWasAudible = false            // what played just before it ran dry was sound, not silence
    private var quietFrames = 0                  // frames played since the last one above the noise floor
    private var starvedFrames = 0
    private var overruns = 0
    private var skips = 0                         // stale audio dropped to get back to the target
    private var lateFrames = 0
    // The sender sends every packet twice. The second copy of a packet that was played already is not a late packet,
    // only the spare; counting it made every restart of a stream look like a burst of lost frames.
    private var recentStarts = [Int64](repeating: -1, count: 16)
    private var recentPos = 0

    init(targetFrames: Int) {
        target = Double(targetFrames)
        samples = [Float](repeating: 0, count: capacity * 2)
    }

    /// Changes the wanted fill. Jumps the read position so the new delay takes effect at once. The jump is by the
    /// difference: the fill of this very moment may be low only because a packet is on its way.
    func setTarget(_ frames: Int) {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        let change = Double(frames) - target
        target = Double(frames)
        if primed && change != 0 { jump(to: max(0, (readPos - change).rounded())) }
    }

    /// Moves the read position. The sound before it fades out over the sound after it, so the jump makes no click.
    private func jump(to position: Double) {
        readPos = position
        slew = 0
        clearFill()
        tailL = lastL
        tailR = lastR
        tailLeft = fadeFrames
        fadeInLeft = fadeFrames
    }

    private func clearFill() {
        guard fillReads > 0 else { return }
        for i in 0..<fillCounts.count { fillCounts[i] = 0 }
        fillReads = 0
        fillFrames = 0
    }

    /// Notes the fill at a read, and once every few seconds returns the fill that was there when packets came on time:
    /// the one that a quarter of the reads exceeded. Not the average: Wi-Fi delivers in bursts at times (measured: twice
    /// in 0.52 s nothing for 88 ms, then all at once), which lowers the average by 15 ms though the delay is the same.
    /// Following the average moved the Macs out of step each time the bursts came or went.
    private func measureFill(_ fill: Double, frames n: Int) -> Double? {
        fillCounts[max(0, min(fillCounts.count - 1, Int(fill / 24)))] += 1
        fillReads += 1
        fillFrames += n
        guard fillFrames >= fillWindow else { return nil }
        var left = fillReads / 4
        var bin = fillCounts.count - 1
        while bin > 0 && left >= Int(fillCounts[bin]) {
            left -= Int(fillCounts[bin])
            bin -= 1
        }
        clearFill()
        return (Double(bin) + 0.5) * 24
    }

    /// Drops everything queued and goes quiet at once (a 2 ms fade-out), then fills up again from the frames written
    /// next. For a sound that is cut on purpose, so it is no glitch and no underrun. The sender uses it when its tap
    /// stops muting the apps: they play for themselves again, and the delayed copy still queued would play over them.
    func flush() {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        guard started else { return }
        if primed {
            tailL = lastL
            tailR = lastR
            tailLeft = fadeFrames
        }
        readPos = Double(writeEnd)
        primed = false
        starving = false
        slew = 0
    }

    /// Writes `frames` stereo Float frames whose first frame has absolute index `start`.
    func write(start: Int64, frames n: Int, _ src: UnsafePointer<Float>) {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }

        // A dry spell counts as an underrun (a glitch) only if the sound came back soon. A long one means the
        // sender stopped capturing because nothing was playing, which is not an error.
        // A dry spell in silence is no glitch (nothing was lost), and neither is one that long
        if starving {
            starving = false
            if starvedFrames < 19_200 && dryWasAudible { underruns += 1 }     // 0.4 s
        }

        let spare = recentStarts.contains(start)
        if !spare {
            recentStarts[recentPos] = start
            recentPos = (recentPos + 1) % recentStarts.count
        }

        let cap = Int64(capacity)
        // An index this far back is no late packet: the stream started over (the sender was replaced), or a stray
        // packet had moved the end far ahead. Without starting over too, everything would count as late, for ever.
        if firstIndex >= 0 && start + Int64(n) < writeEnd - cap {
            if primed {
                tailL = lastL
                tailR = lastR
                tailLeft = fadeFrames
            }
            firstIndex = -1
            started = false
            primed = false
            starving = false
        }
        if firstIndex < 0 {
            firstIndex = start
            writeEnd = start
        }
        if start > writeEnd {
            // Frames that never arrived are silence
            let gap = min(start - writeEnd, cap)
            for k in 0..<gap {
                let p = Int((start - gap + k) % cap) * 2
                samples[p] = 0
                samples[p + 1] = 0
            }
            writeEnd = start
        }
        for i in 0..<n {
            let idx = start + Int64(i)
            if primed && Double(idx) < readPos {
                if !spare { lateFrames += 1 }
                continue
            }
            let p = Int(idx % cap) * 2
            samples[p] = src[i * 2]
            samples[p + 1] = src[i * 2 + 1]
            if idx + 1 > writeEnd { writeEnd = idx + 1 }
        }
    }

    /// Fills `frames` stereo Float frames for playback.
    func read(into dst: UnsafeMutablePointer<Float>, frames n: Int) {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }

        let cap = Int64(capacity)
        if !started {
            guard firstIndex >= 0, Double(writeEnd - firstIndex) >= target else {
                silence(dst, n, from: 0)
                return
            }
            started = true
            readPos = Double(writeEnd) - target
        }
        if !primed {
            guard Double(writeEnd) - readPos >= target else {
                if starving { starvedFrames += n }
                silence(dst, n, from: 0)
                return
            }
            // A stalled reader must resume at the newest target-sized window,
            // rather than play everything that arrived while it was silent.
            readPos = Double(writeEnd) - target
            slew = 0
            clearFill()
            primed = true
            fadeInLeft = fadeFrames
        }
        if Double(writeEnd) - readPos > Double(capacity - 4096) {
            // Writer is far ahead: jump back to the target fill
            jump(to: Double(writeEnd) - target)
            overruns += 1
        }

        // A large burst cannot be caught up by resampling in a useful time.
        // Skip old audio when the queue exceeds the target by 40 ms.
        if Double(writeEnd) - readPos > target + 40 * 48 {
            jump(to: Double(writeEnd) - target)
            skips += 1
        }
        // Resampling handles only real clock drift. Interpolating at a ratio that is only slightly off 1
        // smears the highs all the time, so inside the dead band the stream plays untouched (whole frames,
        // bit-exact); outside it, a fixed gentle ratio runs until the measured error is taken out, and then the
        // fill is measured anew.
        if slew == 0 {
            if let onTime = measureFill(Double(writeEnd) - readPos, frames: n), abs(onTime - target) > deadBand {
                slewLeft = abs(onTime - target)
                slew = onTime > target ? 0.004 : -0.004
            }
        } else {
            slewLeft -= Double(n) * abs(slew)
            if slewLeft <= 0 {
                slew = 0
                readPos = readPos.rounded()
            }
        }
        let ratio = 1.0 + slew

        for i in 0..<n {
            if readPos + 1 >= Double(writeEnd) {
                // Underrun: silence until the buffer refills to the target
                starving = true
                starvedFrames = n - i
                dryWasAudible = quietFrames < 4_800                  // sound within the last 100 ms
                primed = false
                if i > 0 {
                    tailL = dst[(i - 1) * 2]
                    tailR = dst[(i - 1) * 2 + 1]
                } else {
                    tailL = lastL
                    tailR = lastR
                }
                tailLeft = fadeFrames
                silence(dst, n, from: i)
                return
            }
            let i0 = Int64(readPos)
            let frac = Float(readPos - Double(i0))
            let p0 = Int(i0 % cap) * 2
            let p1 = Int((i0 + 1) % cap) * 2
            var l = samples[p0] + (samples[p1] - samples[p0]) * frac
            var r = samples[p0 + 1] + (samples[p1 + 1] - samples[p0 + 1]) * frac
            if fadeInLeft > 0 {
                let g = Float(fadeFrames - fadeInLeft + 1) / Float(fadeFrames + 1)
                l *= g
                r *= g
                fadeInLeft -= 1
            }
            if tailLeft > 0 {                     // the sound from before a jump, fading out under the new one
                let g = Float(tailLeft - 1) / Float(fadeFrames)
                l += tailL * g
                r += tailR * g
                tailLeft -= 1
            }
            dst[i * 2] = l
            dst[i * 2 + 1] = r
            if abs(l) > 0.0003 || abs(r) > 0.0003 { quietFrames = 0 } else { quietFrames += 1 }
            readPos += ratio
        }
        lastL = dst[(n - 1) * 2]
        lastR = dst[(n - 1) * 2 + 1]
    }

    func stats() -> (underruns: Int, overruns: Int, late: Int, skips: Int, fillMs: Double) {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        let fillMs = started ? (Double(writeEnd) - readPos) / 48.0 : 0
        return (underruns, overruns, lateFrames, skips, fillMs)
    }

    /// Silence from frame `from` on, after the fade-out of whatever played just before
    private func silence(_ dst: UnsafeMutablePointer<Float>, _ n: Int, from: Int) {
        var j = from
        while tailLeft > 0 && j < n {
            let g = Float(tailLeft - 1) / Float(fadeFrames)
            dst[j * 2] = tailL * g
            dst[j * 2 + 1] = tailR * g
            tailLeft -= 1
            j += 1
        }
        while j < n {
            dst[j * 2] = 0
            dst[j * 2 + 1] = 0
            j += 1
        }
        lastL = 0
        lastR = 0
    }
}
