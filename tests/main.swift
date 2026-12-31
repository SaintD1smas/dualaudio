import Foundation

// Tests for the audio maths shared by sender and receiver.
// build+run: swiftc -O JitterBuffer.swift Limiter.swift tests/main.swift -o "$TMPDIR/audiotests" && "$TMPDIR/audiotests"

var failures = 0

func check(_ ok: Bool, _ what: String) {
    print(ok ? "PASS  \(what)" : "FAIL  \(what)")
    if !ok { failures += 1 }
}

// MARK: Limiter

func sine(_ frames: Int, amp: Float, hz: Float = 1000) -> [Float] {
    var out = [Float](repeating: 0, count: frames * 2)
    for i in 0..<frames {
        let v = amp * sinf(2 * .pi * hz * Float(i) / 48_000)
        out[i * 2] = v
        out[i * 2 + 1] = v
    }
    return out
}

func run(_ limiter: Limiter, _ input: [Float]) -> [Float] {
    var buf = input
    buf.withUnsafeMutableBufferPointer { limiter.process($0.baseAddress!, frames: input.count / 2) }
    return buf
}

do {
    // A signal under the ceiling comes out unchanged, only delayed
    let input = sine(4800, amp: 0.5)
    let out = run(Limiter(), input)
    var exact = true
    for i in Limiter.lookahead..<4800 where out[i * 2] != input[(i - Limiter.lookahead) * 2] { exact = false }
    check(exact, "limiter: quiet signal passes bit-exact, delayed by the look-ahead")

    // +12 dB over full scale never leaves [-1, 1], and is not squashed far below the ceiling
    let hot = run(Limiter(), sine(48_000, amp: 4))
    let peak = hot.map { abs($0) }.max()!
    let settled = hot[(24_000 * 2)...].map { abs($0) }.max()!
    check(peak <= 1.0, "limiter: +12 dB sine stays within full scale (peak \(peak))")
    check(settled > 0.9 && settled <= 1.0, "limiter: settled peak is close to the ceiling (\(settled))")

    // A lone spike is caught and the level recovers afterwards
    var spike = [Float](repeating: 0, count: 96_000 * 2)
    spike[24_000 * 2] = 8
    spike[24_000 * 2 + 1] = 8
    let quietPart = sine(48_000, amp: 0.5)
    for i in 0..<quietPart.count { spike[48_000 * 2 + i] = quietPart[i] }
    let limiter = Limiter()
    let spiked = run(limiter, spike)
    check(spiked.map { abs($0) }.max()! <= 1.0, "limiter: 18 dB spike stays within full scale")
    let tail = spiked[(90_000 * 2)...].map { abs($0) }.max()!
    check(tail > 0.49, "limiter: gain recovers after the spike (tail peak \(tail))")
    check(limiter.takeDeepestGain() < 0.2, "limiter: reports how deep it reduced")
}

// MARK: Jitter buffer

// Frame i carries a pseudo-random value of magnitude 0.75...1 whose sign alternates with i.
// Interpolating between two neighbours shrinks it well below 0.75, so resampled frames are easy to spot.
func noise(_ i: Int) -> Float {
    var x = UInt32(truncatingIfNeeded: i) &* 2_654_435_761
    x ^= x >> 15
    x = x &* 2_246_822_519
    x ^= x >> 13
    let m = 0.75 + 0.25 * Float(x % 10_000) / 10_000
    return i % 2 == 0 ? m : -m
}

func feed(_ jb: JitterBuffer, from start: Int, count: Int) {
    var chunk = [Float](repeating: 0, count: count * 2)
    for i in 0..<count {
        chunk[i * 2] = noise(start + i)
        chunk[i * 2 + 1] = noise(start + i)
    }
    chunk.withUnsafeBufferPointer { jb.write(start: Int64(start), frames: count, $0.baseAddress!) }
}

func pull(_ jb: JitterBuffer, _ frames: Int) -> [Float] {
    var out = [Float](repeating: 0, count: frames * 2)
    out.withUnsafeMutableBufferPointer { jb.read(into: $0.baseAddress!, frames: frames) }
    return out
}

do {
    // Same clock on both sides, but packets arrive up to 2 slots late (Wi-Fi jitter), so the fill keeps
    // wobbling. After a warm-up almost every output frame must be an untouched input frame.
    let jb = JitterBuffer(targetFrames: 120 * 48)
    let prefill = 120 * 48 / 256 + 2
    for k in 0..<prefill { feed(jb, from: k * 256, count: 256) }
    var delays = SystemRandomNumberGenerator()
    var arrivals = [Int: [Int]]()                 // iteration -> packet numbers arriving then
    for k in 0..<4100 { arrivals[k + Int(delays.next() % 3), default: []].append(prefill + k) }
    var frames = 0
    var smeared = 0
    for it in 0..<4000 {
        for packet in arrivals[it] ?? [] { feed(jb, from: packet * 256, count: 256) }
        let block = pull(jb, 256)
        if it >= 2000 {                           // the first ~10 s may still be pulling the start offset in
            for j in 0..<256 {
                frames += 1
                if abs(block[j * 2]) < 0.75 { smeared += 1 }
            }
        }
    }
    let s = jb.stats()
    check(smeared * 100 < frames, "jitter buffer: equal clocks play the stream untouched, resampled frames \(smeared) of \(frames)")
    check(s.underruns == 0 && s.overruns == 0, "jitter buffer: no underruns or overruns on equal clocks")
}

do {
    // Reader runs 0.1% fast (an extra frame every 4th callback): the fill must stay near the target
    let jb = JitterBuffer(targetFrames: 120 * 48)
    var next = 0
    for _ in 0..<(120 * 48 / 256 + 2) {
        feed(jb, from: next, count: 256)
        next += 256
    }
    var worst = 0.0
    for k in 0..<8000 {                                   // ~43 s of audio
        feed(jb, from: next, count: 256)
        next += 256
        _ = pull(jb, k % 4 == 0 ? 257 : 256)
        if k > 2000 { worst = max(worst, abs(jb.stats().fillMs - 120)) }
    }
    let s = jb.stats()
    check(worst < 15, "jitter buffer: 0.1% clock drift is absorbed, fill stays within 15 ms of target (worst \(worst))")
    check(s.underruns == 0, "jitter buffer: no underruns while absorbing drift")
}

do {
    // The sender stops capturing while nothing plays. A long pause is not a glitch; a short starvation is
    func play(_ jb: JitterBuffer, from first: Int, packets: Int) -> Int {
        for k in 0..<packets { feed(jb, from: (first + k) * 256, count: 256); _ = pull(jb, 256) }
        return first + packets
    }
    let jb = JitterBuffer(targetFrames: 120 * 48)
    var packet = 0
    for k in 0..<30 { feed(jb, from: k * 256, count: 256) }
    packet = 30
    packet = play(jb, from: packet, packets: 200)
    for _ in 0..<600 { _ = pull(jb, 256) }                       // 3.2 s with no packets at all
    packet += 600
    packet = play(jb, from: packet, packets: 200)                // sound comes back
    check(jb.stats().underruns == 0, "jitter buffer: a long pause in the stream is not counted as a glitch (\(jb.stats().underruns))")

    for _ in 0..<40 { _ = pull(jb, 256) }                        // 213 ms starved
    packet += 40
    packet = play(jb, from: packet, packets: 200)
    check(jb.stats().underruns == 1, "jitter buffer: a short starvation is still counted (\(jb.stats().underruns))")
}

do {
    // The sender stops capturing while nothing plays and, on waking, numbers its frames by the time that passed.
    // The first packets after a wake can arrive hundreds of milliseconds late (Wi-Fi waking up). Playback must stay
    // on the sender's timeline: late audio is dropped, everything after it still plays on time. Otherwise the
    // Mac mini ends up behind the MacBook by exactly that delay until the next pause.
    func offset(_ jb: JitterBuffer, readTime: Int, expecting: Int) -> Int? {
        let block = pull(jb, 256)
        let first = block[0]
        guard first != 0 else { return nil }
        for i in max(0, expecting - 20_000)..<(expecting + 20_000) where noise(i) == first && noise(i + 1) == block[2] {
            return i - readTime
        }
        return nil
    }
    let jb = JitterBuffer(targetFrames: 120 * 48)
    var written = 0                                              // packets the sender has produced
    var readTime = 0                                             // frames the receiver has played
    for _ in 0..<30 { feed(jb, from: written * 256, count: 256); written += 1 }
    func steady(_ iterations: Int) {
        for _ in 0..<iterations { feed(jb, from: written * 256, count: 256); written += 1; _ = pull(jb, 256); readTime += 256 }
    }
    steady(200)
    feed(jb, from: written * 256, count: 256); written += 1
    let before = offset(jb, readTime: readTime, expecting: readTime + 30 * 256 - 120 * 48)
    readTime += 256

    for _ in 0..<600 { _ = pull(jb, 256); readTime += 256 }      // asleep for 3 s, no packets
    written += 600                                               // the sender numbers frames by real time
    let held = 40                                                // the first packets after the wake arrive 213 ms late
    for _ in 0..<held { _ = pull(jb, 256); readTime += 256 }
    for k in 0..<held { feed(jb, from: (written + k) * 256, count: 256) }
    written += held
    steady(200)
    feed(jb, from: written * 256, count: 256); written += 1
    let after = offset(jb, readTime: readTime, expecting: readTime + (before ?? 0))
    check(before != nil && after != nil && abs((after ?? 0) - (before ?? 0)) < 512,
          "jitter buffer: after a pause and a late first burst playback stays on the sender's timeline (offset \(before ?? -1) -> \(after ?? -1) frames)")
}

// MARK: Levels

do {
    // BlackHole reports -64 dB ... 0 dB, linear in dB like the built-in speakers (0.75 -> -16 dB on this Mac)
    check(abs(gainForMasterDb(-16, muted: false) - 0.1585) < 0.001, "master: -16 dB is a gain of 0.1585")
    check(gainForMasterDb(0, muted: false) == 1 && gainForMasterDb(6, muted: false) == 1, "master: 0 dB is unity and never boosts")
    check(gainForMasterDb(-64, muted: false) == 0 && gainForMasterDb(-30, muted: true) == 0, "master: bottom of the scale and mute are silent")
    check(abs(masterDbFromScalar(0.75) - -16) < 0.001 && masterDbFromScalar(1) == 0, "master: scalar fallback follows the same 64 dB taper")
}

do {
    var pink = PinkNoise()
    let count = 480_000
    var sum = 0.0, sumSq = 0.0, lag1 = 0.0, prev: Float = 0, peak: Float = 0
    for _ in 0..<count {
        let v = pink.next()
        sum += Double(v)
        sumSq += Double(v * v)
        lag1 += Double(v * prev)
        prev = v
        peak = max(peak, abs(v))
    }
    let rms = (sumSq / Double(count)).squareRoot()
    print("      pink noise rms \(rms), peak \(peak), lag-1 correlation \(lag1 / sumSq)")
    check(abs(rms - 1) < 0.03, "pink noise: unit RMS (\(rms))")
    check(lag1 / sumSq > 0.5, "pink noise: low-frequency weighted, not white")
    check(abs(sum / Double(count)) < 0.05, "pink noise: no DC offset")
}

do {
    // A quiet constant that falls between two 16-bit steps: plain rounding loses it, dither keeps its average
    var dither = Dither()
    let level: Float = 0.3 / 32767
    var total = 0.0
    let count = 200_000
    for _ in 0..<count { total += Double(dither.int16(level)) }
    let mean = total / Double(count)
    check(Int16((level * 32767).rounded()) == 0 && abs(mean - 0.3) < 0.02, "dither: sub-LSB level survives 16-bit quantizing on average (mean \(mean))")
    var clipped = true
    for v: Float in [1, -1, 2, -2] { let q = dither.int16(v); if abs(Int(q)) < 32766 { clipped = false } }
    check(clipped, "dither: full scale stays at the rails, no wrap-around")
}

do {
    // Level comparison: noise goes to one Mac at a time so the ear can judge them against each other
    var test = TestSignal()
    let frames = 4 * 48_000
    let l = UnsafeMutablePointer<Float>.allocate(capacity: frames * 2)
    let m = UnsafeMutablePointer<Float>.allocate(capacity: frames * 2)
    defer { l.deallocate(); m.deallocate() }
    for chunk in 0..<(frames / 4096) { test.fill(local: l + chunk * 8192, mini: m + chunk * 8192, frames: 4096, mode: .alternate) }
    func energy(_ p: UnsafeMutablePointer<Float>, _ from: Int, _ to: Int) -> Double {
        var e = 0.0
        for i in (from * 2)..<(to * 2) { e += Double(p[i] * p[i]) }
        return e / Double(to - from) / 2
    }
    let a = 48_000 / 2                                    // inside the first 2 s slot
    let b = 48_000 * 3                                    // inside the second
    check(energy(l, a, a + 4800) > 0.0005 && energy(m, a, a + 4800) == 0, "level test: first slot plays on the MacBook only")
    check(energy(m, b, b + 4800) > 0.0005 && energy(l, b, b + 4800) == 0, "level test: second slot plays on the Mac mini only")
    let boundary = 2 * 48_000 - 5
    var jump: Float = 0
    for i in boundary..<(boundary + 10) { jump = max(jump, abs(l[i * 2] - l[(i - 1) * 2])) }
    check(jump < 0.02, "level test: slots are faded, no click at the switch (step \(jump))")

    var both = TestSignal()
    both.fill(local: l, mini: m, frames: 4096, mode: .both)
    check(energy(l, 100, 4000) > 0.0005 && energy(m, 100, 4000) > 0.0005, "level test: both mode plays on both")
    check(abs(energy(l, 100, 4000) - energy(m, 100, 4000)) < 1e-9, "level test: both Macs get the identical level")
}

// MARK: Leveler

/// BS.1770 loudness of an interleaved stereo buffer, in LUFS (ungated, which is fine for steady test signals)
func loudness(_ x: [Float]) -> Double {
    var kl = KWeighting(), kr = KWeighting()
    var sum = 0.0
    let frames = x.count / 2
    for i in 0..<frames {
        let l = kl.next(Double(x[i * 2])), r = kr.next(Double(x[i * 2 + 1]))
        sum += l * l + r * r
    }
    return -0.691 + 10 * log10(max(sum / Double(frames), 1e-12))
}

/// Pink noise scaled so that its loudness is `lufs`
func pinkAt(_ lufs: Double, seconds: Int) -> [Float] {
    var pink = PinkNoise()
    var x = [Float](repeating: 0, count: seconds * 48_000 * 2)
    for i in 0..<(seconds * 48_000) {
        let v = pink.next()
        x[i * 2] = v
        x[i * 2 + 1] = v
    }
    let scale = Float(pow(10, (lufs - loudness(x)) / 20))
    return x.map { $0 * scale }
}

/// Runs the leveler over `x` in 512-frame blocks like the capture callback; returns the output and the gain after each block
func runLeveler(_ leveler: Leveler, _ x: [Float]) -> (out: [Float], gains: [Float]) {
    var out = x
    var gains: [Float] = []
    var start = 0
    while start + 512 <= x.count / 2 {
        out.withUnsafeMutableBufferPointer { leveler.process($0.baseAddress! + start * 2, frames: 512) }
        gains.append(leveler.gainDb)
        start += 512
    }
    return (out, gains)
}

do {
    // The K-weighting coefficients are checked against the standard's own reference: a full-scale
    // 997 Hz sine on both channels reads 0 LUFS
    var sine = [Float](repeating: 0, count: 10 * 48_000 * 2)
    for i in 0..<(10 * 48_000) {
        let v = sinf(2 * .pi * 997 * Float(i) / 48_000)
        sine[i * 2] = v
        sine[i * 2 + 1] = v
    }
    let ref = loudness(sine)
    check(abs(ref) < 0.15, "K-weighting: full-scale 997 Hz stereo sine reads 0 LUFS (\(ref))")
}

do {
    func settled(_ inputLufs: Double) -> (outLufs: Double, gain: Float) {
        let leveler = Leveler()
        leveler.enabled = true
        let (out, gains) = runLeveler(leveler, pinkAt(inputLufs, seconds: 90))
        return (loudness(Array(out[(70 * 48_000 * 2)...])), gains.last!)
    }
    let quiet = settled(-30)
    check(abs(quiet.outLufs - -20) < 1.0, "leveler: quiet content (-30 LUFS) is brought to the target (\(quiet.outLufs) LUFS, gain \(quiet.gain) dB)")
    let loud = settled(-10)
    check(abs(loud.outLufs - -20) < 1.0, "leveler: loud content (-10 LUFS) is brought down to the target (\(loud.outLufs) LUFS, gain \(loud.gain) dB)")
    let tiny = settled(-40)
    check(abs(tiny.gain - 12) < 0.3 && abs(tiny.outLufs - -28) < 1.0, "leveler: very quiet content is boosted by 12 dB at most (gain \(tiny.gain) dB)")
    let huge = settled(-2)
    check(abs(huge.gain - -12) < 0.3, "leveler: very loud content is cut by 12 dB at most (gain \(huge.gain) dB)")
}

do {
    // Silence must not make the gain creep up: it holds until sound returns
    let leveler = Leveler()
    leveler.enabled = true
    _ = runLeveler(leveler, pinkAt(-10, seconds: 30))
    let before = leveler.gainDb
    _ = runLeveler(leveler, [Float](repeating: 0, count: 30 * 48_000 * 2))
    check(abs(leveler.gainDb - before) < 0.5 && before < -5, "leveler: gain holds through silence (\(before) -> \(leveler.gainDb) dB)")
}

do {
    // Speed limits: no pumping. Down at most 6 dB/s, up at most 2 dB/s
    let leveler = Leveler()
    leveler.enabled = true
    let input = pinkAt(-35, seconds: 20) + pinkAt(-5, seconds: 20) + pinkAt(-35, seconds: 40)
    let (_, gains) = runLeveler(leveler, input)
    let perSecond = 48_000 / 512
    var fastestDown: Float = 0, fastestUp: Float = 0
    for i in perSecond..<gains.count {
        let d = gains[i] - gains[i - perSecond]
        fastestDown = min(fastestDown, d)
        fastestUp = max(fastestUp, d)
    }
    check(fastestDown > -6.2 && fastestUp < 2.2, "leveler: gain moves at most 6 dB/s down and 2 dB/s up (down \(fastestDown), up \(fastestUp) dB in 1 s)")
}

do {
    // Switching it off returns to a transparent path
    let leveler = Leveler()
    leveler.enabled = true
    _ = runLeveler(leveler, pinkAt(-35, seconds: 30))
    leveler.enabled = false
    let input = pinkAt(-35, seconds: 12)
    let (out, _) = runLeveler(leveler, input)
    let tail = input.count - 512 * 2
    check(leveler.gainDb == 0 && Array(out[tail...]) == Array(input[tail...]), "leveler: off means 0 dB and the signal passes untouched")
}

// MARK: Restore state and tap rules

do {
    let state = RestoreState(previousOutputUID: "BuiltInSpeakerDevice", blackHoleVolume: 0.75, speakersVolume: 0.3125)
    check(RestoreState(text: state.text) == state, "restore state: survives a write and read")
    check(RestoreState(text: "") == nil && RestoreState(text: "garbage\nx=y") == nil, "restore state: empty or damaged files are ignored")
    check(RestoreState(text: "previous_output_uid=X\nblackhole_volume=7\nspeakers_volume=0.5\n") == nil, "restore state: out-of-range volume is rejected")
    check(RestoreState(text: "previous_output_uid=\nblackhole_volume=0.5\nspeakers_volume=0.5\n") == nil, "restore state: missing device is rejected")
}

do {
    let me: pid_t = 100
    check(isExcludedFromTap(bundle: "com.apple.avconferenced", pid: 5, me: me), "tap: Screen Sharing's audio daemon is excluded")
    check(isExcludedFromTap(bundle: "com.apple.ScreenSharing.agent", pid: 5, me: me), "tap: Screen Sharing helpers are excluded, any case")
    check(isExcludedFromTap(bundle: "", pid: 100, me: me), "tap: the sender itself is excluded")
    check(isScreenSharingAudio(bundle: "com.apple.avconferenced") && !isScreenSharingAudio(bundle: ""), "tap: only Screen Sharing's helpers are muted, not the sender itself")
    check(!isExcludedFromTap(bundle: "com.apple.Safari", pid: 5, me: me) && !isExcludedFromTap(bundle: "", pid: 6, me: me), "tap: ordinary apps are captured")
}

// MARK: Capture gate

do {
    var gate = CaptureGate(holdSeconds: 4, capturing: true, now: 0)
    check(!gate.update(playing: false, now: 3.9) && gate.capturing, "capture gate: stays on through a short quiet")
    check(gate.update(playing: false, now: 4.0) && !gate.capturing, "capture gate: stops after the hold time of quiet")
    check(!gate.update(playing: false, now: 60) && !gate.capturing, "capture gate: stays off while it is quiet")
    check(gate.update(playing: true, now: 61) && gate.capturing, "capture gate: starts at once when sound begins")
    check(!gate.update(playing: true, now: 62) && gate.capturing, "capture gate: no change while sound plays")
    _ = gate.update(playing: false, now: 63)
    check(!gate.update(playing: false, now: 65.9) && gate.capturing, "capture gate: the hold counts from the last sound")
    _ = gate.update(playing: true, now: 67)
    check(!gate.update(playing: false, now: 70.9) && gate.capturing, "capture gate: a pause in the sound does not flap it")
    check(gate.update(playing: false, now: 71.0) && !gate.capturing, "capture gate: stops after a long pause")
}

// MARK: Calibration

/// What the MacBook's microphone would record: the sender's calibration sequence played on both Macs, each reaching
/// the microphone after its own delay and at its own level, plus the room's noise. The sequence starts `lead` seconds in.
func simulatedRecording(localDelay: Int, miniDelay: Int, localGain: Float, miniGain: Float,
                        room: Float = 0.0005, lead: Double = 0.55) -> [Float] {
    let total = Int((CalibrationTimeline.total + lead + 2.5) * 48_000)
    var recording = [Float](repeating: 0, count: total)
    var seed: UInt32 = 12345
    for i in 0..<total {
        seed = seed &* 1_664_525 &+ 1_013_904_223
        recording[i] = (Float(seed >> 8) / 8_388_608 - 1) * room
    }
    var test = TestSignal()
    let local = UnsafeMutablePointer<Float>.allocate(capacity: 4096 * 2)
    let mini = UnsafeMutablePointer<Float>.allocate(capacity: 4096 * 2)
    defer { local.deallocate(); mini.deallocate() }
    let offset = Int(lead * 48_000)
    var played = 0
    while played < Int(CalibrationTimeline.total * 48_000) {
        test.fill(local: local, mini: mini, frames: 4096, mode: .calibration)
        for i in 0..<4096 {
            let at = offset + played + i
            if at + localDelay < total { recording[at + localDelay] += local[i * 2] * localGain }
            if at + miniDelay < total { recording[at + miniDelay] += mini[i * 2] * miniGain }
        }
        played += 4096
    }
    return recording
}

do {
    switch analyzeCalibration(simulatedRecording(localDelay: 1_200, miniDelay: 1_680, localGain: 0.5, miniGain: 0.5)) {
    case .success(let r):
        check(abs(r.delayOffsetMs - 10.0) < 0.1, "calibration: the Mac mini 10 ms behind is measured as 10 ms (\(r.delayOffsetMs))")
        check(abs(r.levelDifference) < 0.5, "calibration: equal levels read as equal (\(r.levelDifference) dB)")
        check(r.chirpSpreadMs < 0.1, "calibration: the three chirps agree (\(r.chirpSpreadMs) ms)")
    case .failure(let why):
        check(false, "calibration: analysis failed: \(why.rawValue)")
    }
    switch analyzeCalibration(simulatedRecording(localDelay: 2_400, miniDelay: 1_680, localGain: 0.4, miniGain: 0.2)) {
    case .success(let r):
        check(abs(r.delayOffsetMs - -15.0) < 0.1, "calibration: the Mac mini 15 ms ahead is measured as -15 ms (\(r.delayOffsetMs))")
        check(abs(r.levelDifference - -6.0) < 0.5, "calibration: a mini at half the amplitude reads 6 dB lower (\(r.levelDifference) dB)")
    case .failure(let why):
        check(false, "calibration: analysis failed: \(why.rawValue)")
    }
    let silent = analyzeCalibration(simulatedRecording(localDelay: 0, miniDelay: 0, localGain: 0, miniGain: 0))
    var refused = false
    if case .failure = silent { refused = true }
    check(refused, "calibration: a recording with no test sound is refused")
    let faint = analyzeCalibration(simulatedRecording(localDelay: 0, miniDelay: 0, localGain: 0.002, miniGain: 0.002))
    refused = false
    if case .failure = faint { refused = true }
    check(refused, "calibration: a test sound barely above the room is refused")
}

// MARK: Speaker protection

do {
    func gainAt(_ hz: Float, _ cutoff: Double) -> Double {
        var hp = HighPass(cutoff: cutoff)
        var x = sine(48_000, amp: 0.5, hz: hz)
        x.withUnsafeMutableBufferPointer { hp.process($0.baseAddress!, frames: 48_000) }
        let tail = x[(24_000 * 2)...]
        return 20 * log10(Double(tail.map { abs($0) }.max()!) / 0.5)
    }
    check(abs(gainAt(1_000, 150)) < 0.1, "high-pass: 1 kHz passes untouched (\(gainAt(1_000, 150)) dB)")
    check(abs(gainAt(150, 150) - -3.0) < 0.3, "high-pass: -3 dB at the cutoff (\(gainAt(150, 150)) dB)")
    check(gainAt(40, 150) < -20, "high-pass: deep bass is cut hard (\(gainAt(40, 150)) dB at 40 Hz)")

    // The ceiling is a real limit that can be moved while running
    let limiter = Limiter(ceiling: 0.5)
    let loud = run(limiter, sine(24_000, amp: 2))
    check(loud[(12_000 * 2)...].map { abs($0) }.max()! <= 0.5001, "limiter: a ceiling of 0.5 holds")
    limiter.ceiling = 0.25
    let lower = run(limiter, sine(24_000, amp: 2))
    check(lower[(12_000 * 2)...].map { abs($0) }.max()! <= 0.2501, "limiter: lowering the ceiling while running takes effect")
}

do {
    // The Mac mini's sound coming back 0.6 s later (Screen Sharing) shows as a tail after its burst only
    var recording = simulatedRecording(localDelay: 1_200, miniDelay: 1_200, localGain: 0.5, miniGain: 0.5)
    let echoDelay = Int(0.6 * 48_000)
    let copy = simulatedRecording(localDelay: 0, miniDelay: 1_200, localGain: 0, miniGain: 0.25)   // the mini alone, at -6 dB
    for i in 0..<(recording.count - echoDelay) { recording[i + echoDelay] += copy[i] }
    switch analyzeCalibration(recording) {
    case .success(let r):
        check(r.miniTail - r.localTail > 6, "calibration: a returning copy of the mini's sound shows as a tail (mini \(r.miniTail), MacBook \(r.localTail) dB)")
    case .failure(let why):
        check(false, "calibration: echo analysis failed: \(why.rawValue)")
    }
    if case .success(let clean) = analyzeCalibration(simulatedRecording(localDelay: 1_200, miniDelay: 1_680, localGain: 0.5, miniGain: 0.5)) {
        check(clean.miniTail < 3 && clean.localTail < 3, "calibration: no tails without an echo (mini \(clean.miniTail), MacBook \(clean.localTail) dB)")
    }
}

do {
    // Call detector: microphone and output together, held for 1.5 s, steps DualAudio aside; leaving takes 15 s
    var d = CallDetector()
    var t = 0.0
    func step(_ sees: Bool, _ mic: Bool, seconds: Double) -> Bool {
        var changed = false
        var spent = 0.0
        while spent < seconds {
            if d.update(sees: sees, micStillOpen: mic, now: t) { changed = true }
            t += 0.5
            spent += 0.5
        }
        return changed
    }
    _ = step(false, false, seconds: 20)
    check(!d.active, "call: music and dictation alone (no input and output together) are not a call")
    _ = step(true, false, seconds: 1)
    check(!d.active, "call: a one second blip (a beep while dictating) is not a call")
    _ = step(false, false, seconds: 3)
    _ = step(true, true, seconds: 3)
    check(d.active, "call: microphone and output together for 3 s is a call")
    _ = step(false, true, seconds: 120)
    check(d.active, "call: stays a call while the caller's microphone is open (muted, friend silent)")
    _ = step(false, false, seconds: 10)
    check(d.active, "call: a 10 s gap in the microphone does not end it")
    let ended = step(false, false, seconds: 10)
    check(!d.active && ended, "call: 15 s without the microphone ends it")
    _ = step(true, true, seconds: 3)
    check(d.active, "call: a second call is noticed again")
    check(isNotACallApp(bundle: "com.pais.handy") && isNotACallApp(bundle: "com.granola.app") && !isNotACallApp(bundle: "com.google.Chrome.helper"),
          "call: dictation and the meeting recorder are not calls, the browser is")
}

do {
    // Capture watchdog: a tap that never delivered, with an app playing, is rebuilt; a proven tap never is
    func fresh() -> (CaptureWatchdog, Double, Int64) { (CaptureWatchdog(), 0, 0) }
    // Runs `seconds` of 0.1 s ticks; returns the reasons seen. Frames advance unless `frozen`.
    func run(_ w: inout CaptureWatchdog, _ t: inout Double, _ frames: inout Int64, seconds: Double,
             capturing: Bool = true, expect: Bool = true, heard: Bool = false, frozen: Bool = false)
        -> [CaptureWatchdog.Reason] {
        var seen: [CaptureWatchdog.Reason] = []
        var spent = 0.0
        while spent < seconds {
            if !frozen { frames += 4_800 }
            let r = w.update(capturing: capturing, expectSound: expect, heard: heard, frames: frames, now: t)
            if let reason = r.reason { seen.append(reason); w.tapReplaced(now: t) }
            t += 0.1
            spent += 0.1
        }
        return seen
    }

    var (w, t, f) = fresh()
    check(run(&w, &t, &f, seconds: 60, heard: true).isEmpty, "watchdog: sound arriving is never rebuilt")
    check(run(&w, &t, &f, seconds: 3600).isEmpty, "watchdog: a tap that delivered sound is proven, an hour of silence after it is a pause")

    (w, t, f) = fresh()
    check(run(&w, &t, &f, seconds: 60, expect: false).isEmpty, "watchdog: silence with nothing expected (asleep, call, test) is not rebuilt")
    check(run(&w, &t, &f, seconds: 7).isEmpty, "watchdog: 7 s of silence is not enough")
    check(run(&w, &t, &f, seconds: 2) == [.deaf], "watchdog: 8 s of silence with an app playing rebuilds an unproven tap")

    // Futile rebuilds: at 8 s, again after 30 s, then it gives up
    (w, t, f) = fresh()
    var all = run(&w, &t, &f, seconds: 9)
    check(all == [.deaf], "watchdog: first rebuild after 8 s")
    all = run(&w, &t, &f, seconds: 25)
    check(all.isEmpty, "watchdog: the second waits 30 s")
    all = run(&w, &t, &f, seconds: 10)
    check(all == [.deaf], "watchdog: the second comes after 30 s")
    all = run(&w, &t, &f, seconds: 3000)
    check(all.isEmpty, "watchdog: after two futile rebuilds it stops (idle holder), not one more in 50 minutes")
    w.newAppPlaying()
    all = run(&w, &t, &f, seconds: 400)
    check(all == [.deaf], "watchdog: a newly started app lets it try again, once")

    // A long jump in time (the Mac slept, the process was stopped) is not silence and not a stall
    (w, t, f) = fresh()
    _ = run(&w, &t, &f, seconds: 5)
    t += 20
    check(run(&w, &t, &f, seconds: 3).isEmpty, "watchdog: a 20 s jump in time does not count as 20 s of silence, nor as a stalled capture")
    check(run(&w, &t, &f, seconds: 6) == [.deaf], "watchdog: the silence is counted from after the jump")

    // A cure is reported, and resets the waiting
    (w, t, f) = fresh()
    _ = run(&w, &t, &f, seconds: 9)
    var outcome: CaptureWatchdog.Outcome?
    for _ in 0..<30 {
        f += 4_800
        let r = w.update(capturing: true, expectSound: true, heard: true, frames: f, now: t)
        if let o = r.outcome { outcome = o }
        t += 0.1
    }
    check(outcome == .recovered, "watchdog: sound coming back after a rebuild is reported as a cure")
    check(w.proven, "watchdog: and the new tap counts as proven")

    // A rebuild that changes nothing is reported too
    (w, t, f) = fresh()
    _ = run(&w, &t, &f, seconds: 9)
    outcome = nil
    for _ in 0..<150 {
        f += 4_800
        let r = w.update(capturing: true, expectSound: true, heard: false, frames: f, now: t)
        if let o = r.outcome { outcome = o }
        t += 0.1
    }
    check(outcome == .stillSilent, "watchdog: silence after a rebuild is reported as futile")

    // Stalled capture: callbacks stop while the capture runs
    (w, t, f) = fresh()
    check(run(&w, &t, &f, seconds: 20, heard: true).isEmpty, "watchdog: frames arriving, nothing to do")
    check(run(&w, &t, &f, seconds: 2, heard: true, frozen: true).isEmpty, "watchdog: 2 s without frames is not yet a stall")
    check(run(&w, &t, &f, seconds: 1, heard: true, frozen: true) == [.stalled], "watchdog: 2.5 s without frames is a stall, even for a proven tap")
    check(run(&w, &t, &f, seconds: 9, heard: true, frozen: true).isEmpty, "watchdog: a stall is not retried every tick")
    (w, t, f) = fresh()
    check(run(&w, &t, &f, seconds: 30, capturing: false, frozen: true).isEmpty, "watchdog: a sleeping capture has no frames and no stall")
    check(run(&w, &t, &f, seconds: 2, heard: true, frozen: true).isEmpty, "watchdog: waking up gets a grace period before a stall counts")
}

do {
    // Jitter buffer without clicks: running dry and resuming must not jump
    let jb = JitterBuffer(targetFrames: 120 * 48)
    func tone(_ i: Int) -> Float { 0.5 * sinf(2 * .pi * 440 * Float(i) / 48_000) }
    func put(_ start: Int, _ count: Int) {
        var chunk = [Float](repeating: 0, count: count * 2)
        for i in 0..<count { chunk[i * 2] = tone(start + i); chunk[i * 2 + 1] = tone(start + i) }
        chunk.withUnsafeBufferPointer { jb.write(start: Int64(start), frames: count, $0.baseAddress!) }
    }
    var next = 0
    for _ in 0..<(120 * 48 / 256 + 3) { put(next, 256); next += 256 }
    var out: [Float] = []
    for _ in 0..<20 { put(next, 256); next += 256; out += pull(jb, 256) }       // steady playback
    for _ in 0..<80 { out += pull(jb, 256) }                                    // the stream stops: it runs dry
    for _ in 0..<(120 * 48 / 256 + 3) { put(next, 256); next += 256 }           // and comes back
    for _ in 0..<20 { put(next, 256); next += 256; out += pull(jb, 256) }
    var worst: Float = 0
    for i in 1..<(out.count / 2) { worst = max(worst, abs(out[i * 2] - out[(i - 1) * 2])) }
    // A 0.5 tone at 440 Hz moves at most 0.029 per frame by itself; a hard cut or a hard start would jump by up to 0.5
    check(worst < 0.08, "jitter buffer: running dry and resuming leave no click (largest step \(worst))")
    check(jb.stats().underruns == 1, "jitter buffer: and the dry spell is counted once")
}

do {
    // Every packet is sent twice. A packet that really arrives late is counted once, however many copies come
    let jb = JitterBuffer(targetFrames: 120 * 48)
    var next = 0
    for _ in 0..<(120 * 48 / 256 + 3) { feed(jb, from: next, count: 256); next += 256 }
    let missing = next                                     // this packet is held up in the network
    next += 256
    for _ in 0..<60 {                                      // the stream goes on without it until the reader is past it
        feed(jb, from: next, count: 256)
        _ = pull(jb, 256)
        next += 256
    }
    feed(jb, from: missing, count: 256)                    // it arrives, too late: counted
    feed(jb, from: missing, count: 256)                    // and the spare copy of it: not counted again
    check(jb.stats().late == 256, "jitter buffer: a late packet and its spare copy count once (\(jb.stats().late) frames)")
}

do {
    // A dry spell while silence was playing is not a glitch: nothing audible was lost
    let jb = JitterBuffer(targetFrames: 120 * 48)
    func put(_ start: Int, _ count: Int) {
        let chunk = [Float](repeating: 0, count: count * 2)           // silence
        chunk.withUnsafeBufferPointer { jb.write(start: Int64(start), frames: count, $0.baseAddress!) }
    }
    var next = 0
    for _ in 0..<(120 * 48 / 256 + 3) { put(next, 256); next += 256 }
    for _ in 0..<20 { put(next, 256); next += 256; _ = pull(jb, 256) }
    for _ in 0..<80 { _ = pull(jb, 256) }                                // runs dry
    for _ in 0..<(120 * 48 / 256 + 3) { put(next, 256); next += 256 }  // and comes back
    for _ in 0..<5 { put(next, 256); next += 256; _ = pull(jb, 256) }
    check(jb.stats().underruns == 0, "jitter buffer: running dry while only silence played is not counted as a glitch")
}

do {
    // The sound is cut on purpose (the sender's tap stops muting the apps, which then play for themselves): the delayed
    // copy still queued must stop at once, without a click, and it is not a glitch
    let jb = JitterBuffer(targetFrames: 120 * 48)
    func tone(_ i: Int) -> Float { 0.5 * sinf(2 * .pi * 440 * Float(i) / 48_000) }
    func put(_ start: Int, _ count: Int) {
        var chunk = [Float](repeating: 0, count: count * 2)
        for i in 0..<count { chunk[i * 2] = tone(start + i); chunk[i * 2 + 1] = tone(start + i) }
        chunk.withUnsafeBufferPointer { jb.write(start: Int64(start), frames: count, $0.baseAddress!) }
    }
    var next = 0
    for _ in 0..<(120 * 48 / 256 + 3) { put(next, 256); next += 256 }
    var out: [Float] = []
    for _ in 0..<20 { put(next, 256); next += 256; out += pull(jb, 256) }       // steady playback, 120 ms queued
    let cutAt = out.count / 2
    jb.flush()
    for _ in 0..<40 { out += pull(jb, 256) }                                    // 213 ms, more than the queue held
    var stillSounding = 0
    for i in (cutAt + 96)..<(out.count / 2) where out[i * 2] != 0 { stillSounding += 1 }
    check(stillSounding == 0, "jitter buffer: after a flush nothing queued is played (\(stillSounding) frames still sounded)")
    var worst: Float = 0
    for i in 1..<(out.count / 2) { worst = max(worst, abs(out[i * 2] - out[(i - 1) * 2])) }
    check(worst < 0.08, "jitter buffer: a flush leaves no click (largest step \(worst))")
    for _ in 0..<(120 * 48 / 256 + 3) { put(next, 256); next += 256 }          // the capture is back
    var again: [Float] = []
    for _ in 0..<20 { put(next, 256); next += 256; again += pull(jb, 256) }
    check((again.map { abs($0) }.max() ?? 0) > 0.4, "jitter buffer: after a flush the stream plays again from what is written next")
    let s = jb.stats()
    check(s.underruns == 0 && s.late == 0, "jitter buffer: a flush is no underrun and no late frame (\(s.underruns), \(s.late))")
}

// MARK: Jitter buffer: restarts, bursts, jumps

do {
    // The stream's index starts over (the sender was replaced while the receiver kept running)
    let jb = JitterBuffer(targetFrames: 120 * 48)
    for k in 0..<2000 { feed(jb, from: k * 256, count: 256); _ = pull(jb, 256) }
    var loud = 0
    for k in 0..<400 {
        feed(jb, from: k * 256, count: 256)
        let block = pull(jb, 256)
        if k >= 100 { loud += block.contains { abs($0) > 0.5 } ? 1 : 0 }
    }
    check(loud == 300, "jitter buffer: a stream whose index starts over plays again (\(loud) of 300 blocks)")
    // The same after one stray packet from far in the future
    feed(jb, from: 1 << 50, count: 256)
    loud = 0
    for k in 400..<800 {
        feed(jb, from: k * 256, count: 256)
        let block = pull(jb, 256)
        if k >= 500 { loud += block.contains { abs($0) > 0.5 } ? 1 : 0 }
    }
    check(loud == 300, "jitter buffer: a stray index does not silence the stream (\(loud) of 300 blocks)")
}

do {
    // Wi-Fi that delivers in bursts, as measured between the two Macs (21 Dec 2026): twice in every 0.52 s nothing
    // comes for about 88 ms and then everything at once. The delay must be the same with bursts and without them, or
    // the two Macs drift apart whenever AirDrop or AirPlay discovery wakes up; and nothing may be skipped or resampled.
    func simulate(burstsFrom: Double, to end: Double, seconds: Double) -> (delays: [Double], smeared: Int, jb: JitterBuffer) {
        let jb = JitterBuffer(targetFrames: 150 * 48)
        var arrivals: [(at: Double, packet: Int)] = []
        for k in 0..<Int(seconds * 187.5) {
            let sent = Double(k + 1) * 256 / 48_000
            var at = sent + 0.002 + 0.002 * Double(abs(noise(k)) - 0.75) * 4
            if sent >= burstsFrom && sent < end {
                let phase = sent.truncatingRemainder(dividingBy: 0.524)
                if phase < 0.088 { at += 0.088 - phase }
                if phase >= 0.196 && phase < 0.284 { at += 0.284 - phase }
            }
            arrivals.append((at, k))
        }
        arrivals.sort { $0.at < $1.at }
        var next = 0
        var delays: [Double] = []
        var smeared = 0
        for r in 0..<Int((seconds - 1) * 93.75) {
            let now = Double(r) * 512 / 48_000
            while next < arrivals.count && arrivals[next].at <= now {
                feed(jb, from: arrivals[next].packet * 256, count: 256)
                next += 1
            }
            let block = pull(jb, 512)
            if now > 15 { smeared += (0..<512).filter { abs(block[$0 * 2]) < 0.75 }.count }
            // The delay itself: which frame is playing now
            if r % 94 == 0 && now > 15 {
                let about = Int(now * 48_000) - 150 * 48
                let hit = (about - 5000...about + 5000).first { i in i > 0 && (0..<8).allSatisfy { block[$0 * 2] == noise(i + $0) } }
                if let hit { delays.append((now * 48_000 - Double(hit)) / 48) }
            }
        }
        return (delays, smeared, jb)
    }
    let mixed = simulate(burstsFrom: 30, to: 60, seconds: 90)
    let spread = (mixed.delays.max() ?? 999) - (mixed.delays.min() ?? 0)
    check(mixed.delays.count > 60 && spread < 5,
          "jitter buffer: Wi-Fi bursts do not move the delay (it stays within \(spread) ms over \(mixed.delays.count) readings)")
    check(mixed.smeared < 48_000, "jitter buffer: nor do they set off resampling (\(mixed.smeared) frames)")
    let s = mixed.jb.stats()
    check(s.underruns == 0 && s.skips == 0, "jitter buffer: nor glitches (\(s.underruns) underruns, \(s.skips) skips)")
}

do {
    // A skip of stale audio, and a change of the delay, are faded, not cut
    let jb = JitterBuffer(targetFrames: 120 * 48)
    func put(_ start: Int, _ count: Int) {
        var chunk = [Float](repeating: 0, count: count * 2)
        for i in 0..<count {
            let v = 0.5 * sinf(2 * .pi * 440 * Float(start + i) / 48_000)
            chunk[i * 2] = v
            chunk[i * 2 + 1] = v
        }
        chunk.withUnsafeBufferPointer { jb.write(start: Int64(start), frames: count, $0.baseAddress!) }
    }
    var out: [Float] = []
    func take() { let b = pull(jb, 256); out += (0..<256).map { b[$0 * 2] } }
    var next = 0
    for _ in 0..<200 { put(next, 256); next += 256; take() }
    for _ in 0..<9 { put(next, 256); next += 256 }             // 48 ms too much
    for _ in 0..<50 { put(next, 256); next += 256; take() }
    check(jb.stats().skips == 1, "jitter buffer: a skip of stale audio is counted (\(jb.stats().skips))")
    jb.setTarget(97 * 48)
    for _ in 0..<50 { put(next, 256); next += 256; take() }
    let step = zip(out, out.dropFirst()).map { abs($0 - $1) }.max()!
    check(step < 0.05, "jitter buffer: skips and delay changes make no click (largest step \(step))")
    // A flush followed by a change of the delay must not bring back what was dropped
    jb.flush()
    _ = pull(jb, 256)
    jb.setTarget(120 * 48)
    let after = pull(jb, 256)
    check(after.allSatisfy { $0 == 0 }, "jitter buffer: a delay change after a flush does not replay the dropped audio")
}

do {
    // A broken sample from an app must not reach the filters, which would never forget it
    var x: [Float] = [0.5, .nan, -0.5, .infinity, -.infinity, 1e30, -1, 1.5]
    x.withUnsafeMutableBufferPointer { removeBrokenSamples($0.baseAddress!, count: 8) }
    check(x == [0.5, 0, -0.5, 0, 0, 0, -1, 1.5], "broken samples become silence, the others stay (\(x))")
}

do {
    var p = MiniPresence(now: 0)
    check(p.present, "presence: the mini is assumed to take part at start")
    check(!p.tick(now: 60) && p.present, "presence: never answered, it stays (answers may be blocked, sound goes on as before)")
    _ = p.answer(playing: true, now: 60)
    check(!p.tick(now: 64) && p.present, "presence: 4 s without an answer is a hiccup")
    check(p.tick(now: 66) && !p.present, "presence: 6 s without an answer, gone")
    check(!p.answer(playing: true, now: 67) && !p.present, "presence: one answer is not yet back")
    check(p.answer(playing: true, now: 68) && p.present, "presence: the second answer brings it back")
    check(!p.answer(playing: false, now: 69) && p.present, "presence: one no can be a moment of change")
    check(p.answer(playing: false, now: 70) && !p.present, "presence: two noes, the mini takes no part")
    _ = p.answer(playing: true, now: 71)
    _ = p.answer(playing: false, now: 72)
    check(!p.answer(playing: true, now: 73) && !p.present, "presence: a yes, a no and a yes are not two in a row")
    p.woke(now: 500)
    check(p.silent(now: 501) < 2, "presence: after a sleep the silence is counted anew")
}

do {
    var d = CallDetector()
    _ = d.update(sees: true, micStillOpen: true, now: 0)
    _ = d.update(sees: true, micStillOpen: true, now: 2)
    check(!d.update(sees: false, micStillOpen: false, stillPlaying: true, now: 60) && d.active,
          "calls: muted for a minute with the other side still playing is still a call")
    check(d.update(sees: false, micStillOpen: false, stillPlaying: true, now: 200) && !d.active,
          "calls: three minutes without a microphone ends it, whatever still plays")
}

print(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
