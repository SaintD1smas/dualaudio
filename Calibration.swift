import Accelerate
import Foundation

// Automatic calibration of the two Macs from the MacBook's own microphone.
//
// The sender plays a fixed test sequence (TestSignal, calibration mode) while the microphone records it.
// What the microphone hears at the MacBook, where you sit, is analysed here:
//   - level: pink noise on the MacBook alone, then on the Mac mini alone, compared K-weighted (BS.1770), so the
//     two Macs can be made equally loud at your place;
//   - delay: an up-chirp on the MacBook and a down-chirp on the Mac mini start at the same instant; where their
//     matched-filter peaks land says how far one Mac is behind the other, to a fraction of a millisecond.
// Timing is relative inside one recording, so it does not depend on when the sequence started.

enum Chirp {
    static let sampleRate = 48_000
    static let length = 7_200                       // 150 ms
    static let amplitude: Float = 0.3

    /// Linear sweep between 1 kHz and 9 kHz (small speakers cannot do bass), Hann-windowed
    static func make(up: Bool) -> [Float] {
        let (f0, f1): (Double, Double) = up ? (1_000, 9_000) : (9_000, 1_000)
        let duration = Double(length) / Double(sampleRate)
        return (0..<length).map { i in
            let t = Double(i) / Double(sampleRate)
            let phase = 2 * Double.pi * (f0 * t + (f1 - f0) * t * t / (2 * duration))
            let window = 0.5 - 0.5 * cos(2 * Double.pi * Double(i) / Double(length - 1))
            return Float(sin(phase) * window)
        }
    }

    static let up = make(up: true)                  // played on the MacBook
    static let down = make(up: false)               // played on the Mac mini
}

/// The test sequence, in seconds from its start. Both Macs get it at once; each sound goes to one of them.
enum CalibrationTimeline {
    static let localNoise = 1.0...4.0
    static let miniNoise = 5.0...8.0
    static let chirpStarts = [9.0, 10.0, 11.0]
    static let total = 13.0
}

struct CalibrationResult {
    var localLevel: Double          // K-weighted level at the microphone, dB (relative)
    var miniLevel: Double
    var floorLevel: Double          // the room's own level
    var delayOffsetMs: Double       // positive: the Mac mini is behind the MacBook
    var chirpQuality: Double        // peak over average of the matched filter, worst of the chirps
    var chirpSpreadMs: Double       // how much the three chirps disagree
    // What is still heard in the silence just after each noise burst, in dB above the room. A tail after the Mac
    // mini's burst that is not matched after the MacBook's is the Mac mini's sound coming back (an echo).
    var localTail: Double
    var miniTail: Double

    /// Positive: the Mac mini is louder
    var levelDifference: Double { miniLevel - localLevel }
}

enum CalibrationFailure: String, Error {
    case noSequence = "No test signal heard. Check that DualAudio is on and the microphone is allowed"
    case tooQuiet = "Too quiet or too noisy to measure: turn the volume up with the keys and quieten the room"
    case noChirps = "Could not measure the delay precisely: try again in a quiet room"
}

/// Correlates `signal[range]` with `template` and returns where it matches best, with how sharp the match is
func matchedPeak(_ signal: [Float], template: [Float], from: Int, to: Int) -> (index: Int, ratio: Double)? {
    let start = max(0, from)
    let end = min(signal.count, to)
    let count = end - start - template.count + 1
    guard count > 1 else { return nil }
    var result = [Float](repeating: 0, count: count)
    signal.withUnsafeBufferPointer { s in
        template.withUnsafeBufferPointer { t in
            vDSP_conv(s.baseAddress! + start, 1, t.baseAddress!, 1, &result, 1, vDSP_Length(count), vDSP_Length(template.count))
        }
    }
    var best = 0
    var bestValue: Float = 0
    var sum = 0.0
    for (i, v) in result.enumerated() {
        let a = abs(v)
        sum += Double(a)
        if a > bestValue { bestValue = a; best = i }
    }
    let mean = sum / Double(count)
    guard mean > 0 else { return nil }
    // Parabolic interpolation around the peak: finer than one sample
    var fine = Double(best)
    if best > 0 && best < count - 1 {
        let a = Double(abs(result[best - 1])), b = Double(abs(result[best])), c = Double(abs(result[best + 1]))
        let denominator = a - 2 * b + c
        if denominator != 0 { fine += 0.5 * (a - c) / denominator }
    }
    return (start + Int(fine.rounded()) , Double(bestValue) / mean)
}

/// Analyses a mono 48 kHz microphone recording of the calibration sequence
func analyzeCalibration(_ recording: [Float]) -> Result<CalibrationResult, CalibrationFailure> {
    let rate = Double(Chirp.sampleRate)
    guard recording.count > Int(rate * 8) else { return .failure(.noSequence) }

    // K-weighted copy: level comparisons follow loudness, not raw energy
    var weighting = KWeighting()
    let weighted = recording.map { Float(weighting.next(Double($0))) }
    let frame = 960                                          // 20 ms
    let frames = weighted.count / frame
    let power: [Double] = (0..<frames).map { f in
        var sum = 0.0
        for i in (f * frame)..<((f + 1) * frame) { sum += Double(weighted[i] * weighted[i]) }
        return sum / Double(frame)
    }
    func db(_ p: Double) -> Double { 10 * log10(max(p, 1e-14)) }

    // The room, before anything plays: the recording starts first and the sequence begins with a second of silence
    let floorFrames = Array(power[0..<min(frames, 17)]).sorted()      // first ~0.34 s
    let floorPower = floorFrames[floorFrames.count / 2]

    // Onset of the MacBook's noise: 12 dB above the room for 100 ms
    let threshold = floorPower * pow(10, 1.2)
    var onset: Int?
    var run = 0
    for f in 0..<frames {
        run = power[f] > threshold ? run + 1 : 0
        if run >= 5 { onset = f - 4; break }
    }
    guard let onsetFrame = onset else { return .failure(.noSequence) }
    let t0 = Double(onsetFrame * frame) / rate          // where the MacBook's noise begins in the recording

    func level(from a: Double, to b: Double) -> Double? {
        let first = Int((t0 + a) * rate), last = Int((t0 + b) * rate)
        guard first >= 0, last <= weighted.count else { return nil }
        var sum = 0.0
        for i in first..<last { sum += Double(weighted[i] * weighted[i]) }
        let p = sum / Double(last - first) - floorPower
        return p > 0 ? db(p) : nil
    }
    // Central parts of the two noise bursts (a margin of 0.4 s absorbs a delay difference between the Macs)
    let localSpan = CalibrationTimeline.localNoise
    let miniShift = CalibrationTimeline.miniNoise.lowerBound - localSpan.lowerBound
    guard let localLevel = level(from: 0.4, to: localSpan.upperBound - localSpan.lowerBound - 0.4),
          let miniLevel = level(from: miniShift + 0.4, to: miniShift + localSpan.upperBound - localSpan.lowerBound - 0.4) else {
        return .failure(.noSequence)
    }
    let floorLevel = db(floorPower)
    guard localLevel - floorLevel >= 15, miniLevel - floorLevel >= 15 else { return .failure(.tooQuiet) }

    // The silence after each burst: 0.25 s to 0.75 s after it ended (the fade and the room's own decay are over)
    func tail(after end: Double) -> Double {
        let first = Int((t0 + end - localSpan.lowerBound + 0.25) * rate), last = Int((t0 + end - localSpan.lowerBound + 0.75) * rate)
        guard first >= 0, last <= weighted.count else { return -99 }
        var sum = 0.0
        for i in first..<last { sum += Double(weighted[i] * weighted[i]) }
        let p = sum / Double(last - first) - floorPower
        return p > 0 ? max(-99, db(p) - floorLevel) : -99
    }
    let localTail = tail(after: CalibrationTimeline.localNoise.upperBound)
    let miniTail = tail(after: CalibrationTimeline.miniNoise.upperBound)

    // Chirps: where each one lands on the recording, MacBook (up) and Mac mini (down)
    let chirpShift = CalibrationTimeline.chirpStarts[0] - localSpan.lowerBound
    var offsets: [Double] = []
    var worstQuality = Double.infinity
    for k in 0..<CalibrationTimeline.chirpStarts.count {
        let nominal = t0 + chirpShift + Double(k)
        let from = Int((nominal - 0.35) * rate)
        let to = Int((nominal + 0.55) * rate) + Chirp.length
        guard let local = matchedPeak(recording, template: Chirp.up, from: from, to: to),
              let mini = matchedPeak(recording, template: Chirp.down, from: from, to: to) else { continue }
        worstQuality = min(worstQuality, local.ratio, mini.ratio)
        offsets.append(Double(mini.index - local.index) / rate * 1000)
    }
    guard offsets.count >= 2, worstQuality >= 6 else { return .failure(.noChirps) }
    offsets.sort()
    let median = offsets[offsets.count / 2]
    return .success(CalibrationResult(localLevel: localLevel, miniLevel: miniLevel, floorLevel: floorLevel,
                                      delayOffsetMs: median, chirpQuality: worstQuality,
                                      chirpSpreadMs: offsets.last! - offsets.first!,
                                      localTail: localTail, miniTail: miniTail))
}
