import Foundation

// Automatic loudness leveling for DualAudioSender. Quiet content (a film's dialogue) is brought up and loud
// content (a mastered track) down toward one loudness, so the volume keys mean the same thing for everything
// that is played. It acts on the captured audio before both outputs, so the MacBook and the Mac mini always
// get the same gain and stay level with each other.
//
// It is built not to pump: loudness is measured over seconds, the gain moves slowly (up 2 dB/s, down 6 dB/s),
// it never goes beyond +12 / -12 dB, and it holds through silence and pauses instead of creeping up. Fast peaks are the
// limiter's job, not this one's.

/// ITU-R BS.1770 K-weighting at 48 kHz (a high shelf and the RLB high-pass), one channel.
/// Double precision: the high-pass has poles very close to 1.
struct KWeighting {
    private var x1 = 0.0, x2 = 0.0, y1 = 0.0, y2 = 0.0
    private var u1 = 0.0, u2 = 0.0, v1 = 0.0, v2 = 0.0

    mutating func next(_ x: Double) -> Double {
        let y = 1.53512485958697 * x - 2.69169618940638 * x1 + 1.19839281085285 * x2
            + 1.69065929318241 * y1 - 0.73248077421585 * y2
        x2 = x1; x1 = x; y2 = y1; y1 = y
        let v = y - 2 * u1 + u2 + 1.99004745483398 * v1 - 0.99007225036621 * v2
        u2 = u1; u1 = y; v2 = v1; v1 = v
        return v
    }
}

final class Leveler {
    static let target: Float = -20          // LUFS the content is brought to
    static let maxBoost: Float = 12         // dB
    static let maxCut: Float = -12          // dB
    static let gate: Float = -50            // LUFS: below this the signal counts as silence and the gain holds
    static let upRate: Float = 2            // dB per second
    static let downRate: Float = 6          // dB per second

    var enabled = false
    private(set) var gainDb: Float = 0

    private var left = KWeighting()
    private var right = KWeighting()
    private var power = 0.0                  // K-weighted power averaged over ~2 s: the loudness being leveled
    private var recent = 0.0                 // the same over ~50 ms: tells whether sound is playing right now
    private var gain: Float = 1
    private let slow = 1 - exp(-1 / (2.0 * 48_000))     // symmetric, so the average is not biased upward by peaks
    private let quick = 1 - exp(-1 / (0.05 * 48_000))

    /// Measures and levels `frames` interleaved stereo Float frames in place.
    func process(_ p: UnsafeMutablePointer<Float>, frames n: Int) {
        for i in 0..<n {
            let l = left.next(Double(p[i * 2]))
            let r = right.next(Double(p[i * 2 + 1]))
            let instant = l * l + r * r
            power += (instant - power) * slow
            recent += (instant - recent) * quick
        }

        let dt = Float(n) / 48_000
        var wanted: Float = 0
        if enabled {
            let loudness = Float(-0.691 + 10 * log10(max(power, 1e-12)))
            let now = Float(-0.691 + 10 * log10(max(recent, 1e-12)))
            // The 2 s average keeps "remembering" a loud passage after it stopped, which would look like
            // quiet content. So when sound has just ended or is below the gate, the gain holds.
            let playing = now > Leveler.gate && now > loudness - 6
            wanted = playing
                ? max(Leveler.maxCut, min(Leveler.maxBoost, Leveler.target - loudness))
                : gainDb
        }
        gainDb += max(-Leveler.downRate * dt, min(Leveler.upRate * dt, wanted - gainDb))

        let from = gain
        let to = dbToGain(gainDb)
        if from != 1 || to != 1 {
            for i in 0..<n {
                let g = from + (to - from) * Float(i + 1) / Float(n)    // ramp across the block: no zipper noise
                p[i * 2] *= g
                p[i * 2 + 1] *= g
            }
        }
        gain = to
    }
}
