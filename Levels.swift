import Foundation

// Level maths shared by DualAudioSender and the tests.
//
// Loudness model: the hardware volume of both speakers is pinned at 1.0 and
// every level is a digital gain in dB, so one trim per device keeps the two Macs equal at every volume.
//   acoustic level = master (volume keys, dB) + boost + trim of that device, then a limiter.

func dbToGain(_ db: Float) -> Float { powf(10, db / 20) }

/// BlackHole's own volume scale: 0...1 maps to -64...0 dB, linear in dB, exactly like the built-in
/// speakers (BlackHole reports -16 dB at 0.75). Used when the device cannot report dB itself.
func masterDbFromScalar(_ scalar: Float) -> Float { -64 * (1 - max(0, min(1, scalar))) }

/// Gain for the volume keys. The keys never boost (that is `boost_db`), and the bottom of the scale is silence.
func gainForMasterDb(_ db: Float, muted: Bool) -> Float {
    if muted || db <= -63.5 { return 0 }
    return dbToGain(min(0, db))
}

/// Pink noise (Paul Kellet's filter), scaled to unit RMS. Deterministic, so tests can rely on it.
struct PinkNoise {
    private var seed: UInt32 = 0x1234_ABCD
    private var b0: Float = 0, b1: Float = 0, b2: Float = 0
    private static let unity: Float = 0.5754          // measured: the raw filter output has an RMS of 1.738

    mutating func next() -> Float {
        seed ^= seed << 13
        seed ^= seed >> 17
        seed ^= seed << 5
        let white = Float(seed >> 8) / 8_388_608 - 1
        b0 = 0.99765 * b0 + white * 0.0990460
        b1 = 0.96300 * b1 + white * 0.2965164
        b2 = 0.57000 * b2 + white * 1.0526913
        return (b0 + b1 + b2 + white * 0.1848) * PinkNoise.unity
    }
}

/// Float (-1...1) to Int16 with triangular dither of one step. Without it, quiet passages (the keys can
/// turn the level down by 64 dB) are quantized into distortion instead of a faint, even hiss.
struct Dither {
    private var seed: UInt32 = 0x9E37_79B9

    private mutating func uniform() -> Float {
        seed ^= seed << 13
        seed ^= seed >> 17
        seed ^= seed << 5
        return Float(seed >> 8) / 16_777_216
    }

    mutating func int16(_ v: Float) -> Int16 {
        let x = v * 32767 + (uniform() - uniform())
        return Int16(max(-32768, min(32767, x.rounded())))
    }
}

/// Test sounds for the two Macs, same level on both.
///   alternate: noise on one Mac at a time, 2 s each, with short fades (to judge the levels by ear)
///   both: noise on both at once
///   calibration: the fixed sequence that `analyzeCalibration` measures (noise on the MacBook, noise on the
///                Mac mini, then three chirps starting together), see Calibration.swift
struct TestSignal {
    enum Mode { case alternate, both, calibration }

    static let slot = 2 * 48_000
    static let fade = 480
    static let level: Float = 0.0316          // -30 dBFS RMS, before the master, boost and trims
    static let calibrationLevel: Float = 0.063 // -24 dBFS RMS: louder, so the microphone hears it well above the room

    private var noise = PinkNoise()
    private var position = 0

    /// 1 inside `span` (seconds), ramping at the edges, else 0
    private func burst(_ span: ClosedRange<Double>) -> Float {
        let start = Int(span.lowerBound * 48_000), end = Int(span.upperBound * 48_000)
        guard position >= start && position < end else { return 0 }
        return Float(min(position - start, end - position, TestSignal.fade)) / Float(TestSignal.fade)
    }

    mutating func fill(local: UnsafeMutablePointer<Float>, mini: UnsafeMutablePointer<Float>, frames: Int, mode: Mode) {
        for i in 0..<frames {
            let n = noise.next() * (mode == .calibration ? TestSignal.calibrationLevel : TestSignal.level)
            var l: Float = 0
            var m: Float = 0
            switch mode {
            case .both:
                l = n
                m = n
            case .alternate:
                let inSlot = position % TestSignal.slot
                let edge = Float(min(inSlot, TestSignal.slot - inSlot, TestSignal.fade)) / Float(TestSignal.fade)
                if (position / TestSignal.slot) % 2 == 0 { l = n * edge } else { m = n * edge }
            case .calibration:
                l = n * burst(CalibrationTimeline.localNoise)
                m = n * burst(CalibrationTimeline.miniNoise)
                for start in CalibrationTimeline.chirpStarts.map({ Int($0 * 48_000) }) where position >= start && position < start + Chirp.length {
                    l += Chirp.up[position - start] * Chirp.amplitude
                    m += Chirp.down[position - start] * Chirp.amplitude
                }
            }
            local[i * 2] = l
            local[i * 2 + 1] = l
            mini[i * 2] = m
            mini[i * 2 + 1] = m
            position += 1
        }
    }
}

/// Second-order Butterworth high-pass for stereo at 48 kHz. Small speakers cannot play bass, yet bass is most of a
/// signal's peak energy: sending it only makes the speaker rattle and distort at high volume, and takes headroom
/// the limiter then has to claw back. Cutting it below what the speaker reproduces gives more clean loudness.
struct HighPass {
    private let b0: Double, b1: Double, b2: Double, a1: Double, a2: Double
    private var x1 = (0.0, 0.0), x2 = (0.0, 0.0), y1 = (0.0, 0.0), y2 = (0.0, 0.0)

    init(cutoff: Double) {
        let w = 2 * Double.pi * cutoff / 48_000
        let alpha = sin(w) / (2 * (1 / 2.0.squareRoot()))
        let a0 = 1 + alpha
        b0 = (1 + cos(w)) / 2 / a0
        b1 = -(1 + cos(w)) / a0
        b2 = b0
        a1 = -2 * cos(w) / a0
        a2 = (1 - alpha) / a0
    }

    /// Filters `frames` interleaved stereo Float frames in place
    mutating func process(_ p: UnsafeMutablePointer<Float>, frames n: Int) {
        for i in 0..<n {
            let l = Double(p[i * 2]), r = Double(p[i * 2 + 1])
            let yl = b0 * l + b1 * x1.0 + b2 * x2.0 - a1 * y1.0 - a2 * y2.0
            let yr = b0 * r + b1 * x1.1 + b2 * x2.1 - a1 * y1.1 - a2 * y2.1
            x2 = x1; x1 = (l, r)
            y2 = y1; y1 = (yl, yr)
            p[i * 2] = Float(yl)
            p[i * 2 + 1] = Float(yr)
        }
    }
}

/// Replaces samples that are no sound (NaN, infinity, absurdly large) with silence. An app with a bug can put one into
/// the captured mix, and a single NaN stays in a recursive filter for ever: both Macs would play garbage from then on.
func removeBrokenSamples(_ p: UnsafeMutablePointer<Float>, count: Int) {
    for i in 0..<count where !(abs(p[i]) < 64) { p[i] = 0 }        // a comparison with NaN is false
}
