import Foundation

// Look-ahead peak limiter, stereo-linked, used by DualAudioSender on both outputs.
// The hardware volume is capped and the captured signal is quiet (peaks around -15 dBFS), so the
// sender boosts it digitally; the limiter keeps that boost from clipping. Gain starts to drop
// `lookahead` frames before a loud peak reaches the output, then recovers over ~100 ms.
// It delays the signal by `lookahead` frames, so every output path must go through one to stay in sync.

final class Limiter {
    static let lookahead = 96                          // 2 ms at 48 kHz

    /// Linear peak the output may not exceed. Can be changed while running (one value, read per call).
    var ceiling: Float
    private let attack = 1 - expf(-5 / Float(Limiter.lookahead))
    private let release = 1 - expf(-1 / (0.1 * 48_000))
    private let delayed: UnsafeMutablePointer<Float>   // interleaved stereo ring, `lookahead` frames
    private let required: UnsafeMutablePointer<Float>  // gain each recent frame needs to stay under the ceiling
    private var pos = 0
    private var quiet = Limiter.lookahead              // frames since a frame last needed reduction
    private var gain: Float = 1
    private var deepest: Float = 1

    init(ceiling: Float = 0.97) {
        self.ceiling = ceiling
        delayed = .allocate(capacity: Limiter.lookahead * 2)
        delayed.initialize(repeating: 0, count: Limiter.lookahead * 2)
        required = .allocate(capacity: Limiter.lookahead)
        required.initialize(repeating: 1, count: Limiter.lookahead)
    }

    deinit {
        delayed.deallocate()
        required.deallocate()
    }

    /// Lowest gain applied since the last call, as a linear factor (1 = the limiter did nothing).
    func takeDeepestGain() -> Float {
        let d = deepest
        deepest = 1
        return d
    }

    /// Limits `frames` interleaved stereo Float frames in place.
    func process(_ p: UnsafeMutablePointer<Float>, frames n: Int) {
        let look = Limiter.lookahead
        for i in 0..<n {
            let l = p[i * 2]
            let r = p[i * 2 + 1]
            let peak = max(abs(l), abs(r))
            let need: Float = peak > ceiling ? ceiling / peak : 1
            required[pos] = need
            quiet = need < 1 ? 0 : min(quiet + 1, look)

            var lowest: Float = 1
            if quiet < look {
                for k in 0..<look { lowest = min(lowest, required[k]) }
            }
            gain += (lowest - gain) * (lowest < gain ? attack : release)
            deepest = min(deepest, gain)

            // The attack is exponential, so a few percent of a big reduction can still be missing
            // when the peak arrives. The clamp absorbs that (well under 1 dB).
            p[i * 2] = max(-1, min(1, delayed[pos * 2] * gain))
            p[i * 2 + 1] = max(-1, min(1, delayed[pos * 2 + 1] * gain))
            delayed[pos * 2] = l
            delayed[pos * 2 + 1] = r
            pos = pos + 1 == look ? 0 : pos + 1
        }
    }
}
