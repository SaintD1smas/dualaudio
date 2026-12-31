import AppKit
import Combine
import CoreAudio
import ServiceManagement
import SwiftUI

// DualAudio menu bar app: one click on the speaker icon opens a panel to switch DualAudio on and off,
// set the loudness boost and the level of each Mac, choose the latency mode and fine-tune the delay between them.
// Everything goes through ~/.dualaudio/control (read by the sender every 0.25 s) and dualaudio.sh.
// build: swiftc -O menubar.swift -o DualAudio.app/Contents/MacOS/DualAudio && codesign --force --sign - DualAudio.app
// preview to PNG: swiftc -O -D SNAPSHOT menubar.swift -o "$TMPDIR/preview" && "$TMPDIR/preview" out.png [dark]

// MARK: Language

enum Language: String { case uk, en }

/// The language picked in the settings, else the system's. The pick is kept in a file, because `dualaudio.sh language`
/// writes it and passes it on to the Mac mini
func currentLanguage() -> Language {
    let file = NSHomeDirectory() + "/.dualaudio/language"
    let picked = (try? String(contentsOfFile: file, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
    return Language(rawValue: picked ?? "") ?? ((Locale.preferredLanguages.first ?? "").hasPrefix("uk") ? .uk : .en)
}

var uiLanguage = currentLanguage()

/// Every text of the panel, Ukrainian and English side by side, so that neither can be forgotten
func tr(_ uk: String, _ en: String) -> String { uiLanguage == .uk ? uk : en }

/// Why the delay could not be measured: the calibration reports a code, and an English text for the Terminal
func calibrationFailure(_ f: [String: String]) -> String {
    switch f["code"] {
    case "noSequence": return tr("Не чути тестового сигналу. Перевірте, що DualAudio увімкнено, а мікрофон дозволено",
                                 "No test signal heard. Check that DualAudio is on and the microphone is allowed")
    case "tooQuiet": return tr("Занадто тихо або шумно для вимірювання: додайте гучності клавішами та зменште шум у кімнаті",
                               "Too quiet or too noisy to measure: turn the volume up with the keys and quieten the room")
    case "noChirps": return tr("Не вдалося точно виміряти затримку: повторіть у тиші",
                               "Could not measure the delay precisely: try again in a quiet room")
    case "noMic": return tr("Не вдалося відкрити мікрофон MacBook",
                            "Could not open the MacBook's microphone")
    case "micSilent": return tr("Мікрофон не віддає звук: дозвольте DualAudio або Терміналу доступ до мікрофона в параметрах",
                                "The microphone gives no sound: allow DualAudio or Terminal to use it in System Settings")
    case "notOn": return tr("Спочатку увімкніть DualAudio", "Switch DualAudio on first")
    case "playing": return tr("Зараз щось грає. Поставте на паузу, зачекайте 10 секунд і повторіть",
                              "Something is playing. Pause it, wait 10 seconds and try again")
    case "offset": let ms = f["delay_offset_ms"] ?? "?"
        return tr("Зсув \(ms) мс завеликий, щоб йому вірити",
                  "An offset of \(ms) ms is too large to be believed")
    default: return f["reason"] ?? tr("Вимірювання не вдалося", "The measurement failed")
    }
}

// MARK: Model

final class MenuModel: ObservableObject {
    enum Phase { case checking, off, on, partial(String), failed(String) }

    @Published var lang = uiLanguage
    @Published var phase = Phase.checking
    @Published var busy = false
    @Published var miniOnline = false
    @Published var miniPaused = false       // switched off with the button on the mini itself
    @Published var miniAside = false        // headphones or another output chosen on the mini
    @Published var miniInCall = false       // a call on the mini itself
    @Published var glitchRecently = false
    @Published var peakLocalDb = -90.0
    @Published var peakMiniDb = -90.0
    @Published var masterDb = 0.0           // the volume keys, as the sender reads them
    @Published var busyText = ""
    @Published var calibrating = false
    @Published var calibrationResult: String?
    @Published var awakeHolder = ""       // apps that keep the capture awake with nothing to hear (it then looks like a call)
    @Published var persistentHolder = ""   // an app keeping its audio open: a sleeping capture cannot hear it start
    @Published var notice: String?
    @Published var launchAtLogin = false
    @Published var capturing = true         // the sender captures only while something plays
    @Published var elsewhere = false        // the sound goes to AirPods or another device: the sender has stepped aside
    @Published var inCall = false           // a call is going on: the sender has stepped aside (sound only on the MacBook)
    @Published var latency = "safe"         // safe: 150 ms buffer on the mini, fast: 30 ms (wired mini)
    @Published var comparing = false
    @Published var autoShown = 0            // the leveler's gain, smoothed so the figure does not flicker
    @Published var limitShown = 0.0         // the limiter's depth, held for a moment once it acted
    @Published var systemMuted = false
    // The MacBook speakers' own volume: what the volume keys move, and what the Mac mini follows
    @Published var systemVolume = 0.5 { didSet { if !readingVolume { writeSystemVolume() } } }

    // Levels persisted in the control file
    @Published var boostDb = 0.0 { didSet { levelChanged() } }
    @Published var miniDb = 0.0 { didSet { levelChanged() } }
    @Published var localDb = 0.0 { didSet { levelChanged() } }
    @Published var delayMs = 155 { didSet { levelChanged() } }
    @Published var autoLevel = false { didSet { levelChanged() } }
    @Published var captureOnlyWhenPlaying = true { didSet { levelChanged() } }
    // The loudest peak each speaker is asked for (dBFS). Past what a small speaker plays cleanly it crackles.
    @Published var miniCeiling = -6.0 { didSet { levelChanged() } }
    @Published var localCeiling = -3.0 { didSet { levelChanged() } }
    @Published var miniOn = true { didSet { levelChanged() } }        // the Mac mini can be switched off on its own
    @Published var pauseForCalls = true { didSet { levelChanged() } } // step aside while a call (Meet, Zoom, FaceTime) is going on

    private let script: URL
    private let controlURL = URL(fileURLWithPath: NSHomeDirectory() + "/.dualaudio/control")
    private let meterURL = URL(fileURLWithPath: NSHomeDirectory() + "/.dualaudio/meter")
    private let testURL = URL(fileURLWithPath: NSHomeDirectory() + "/.dualaudio/test")
    private var loading = false
    private var lastEdit = Date.distantPast
    private var saveWork: DispatchWorkItem?
    private var statusTimer: Timer?
    private var meterTimer: Timer?
    private var checking = false
    private var lastCounters: (underruns: Int, late: Int)?
    private var resumeUntil = Date.distantPast, lastResume = Date.distantPast
    private var lastGlitch = Date.distantPast
    private var restoring = false
    private var route = "native"             // kept as it is in the file: only dualaudio.sh changes it
    private var readingVolume = false
    private var speakerID: AudioDeviceID?

    init() {
        // DualAudio.app sits in the project folder next to dualaudio.sh
        script = Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("dualaudio.sh")
    }

    /// The volume keys as a percentage of their range (BlackHole reports -64...0 dB)
    var masterPercent: Int { Int(max(0, min(100, ((masterDb + 64) / 64 * 100).rounded()))) }

    var isOn: Bool {
        switch phase {
        case .on, .partial: return true
        default: return false
        }
    }

    func start() {
        resumeUntil = Date().addingTimeInterval(150)
        launchAtLogin = SMAppService.mainApp.status == .enabled
        readControl()
        statusTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in self?.refresh() }
        refresh()
    }

    /// The meter only needs to move while the panel is open.
    func setPanelVisible(_ visible: Bool) {
        meterTimer?.invalidate()
        meterTimer = nil
        guard visible else {
            stopComparing()
            return
        }
        readControl()
        readSystemVolume()
        refresh()
        meterTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in self?.readMeter() }
    }

    // MARK: Control file

    private func readControl() {
        guard Date().timeIntervalSince(lastEdit) > 2,
              let text = try? String(contentsOf: controlURL, encoding: .utf8) else { return }
        loading = true
        defer { loading = false }
        for line in text.split(separator: "\n") {
            let kv = line.split(separator: "=", maxSplits: 1)
            guard kv.count == 2 else { continue }
            if kv[0] == "latency" {
                latency = kv[1] == "fast" ? "fast" : "safe"
                continue
            }
            if kv[0] == "route" {
                route = String(kv[1])
                continue
            }
            if kv[0] == "capture" {
                captureOnlyWhenPlaying = kv[1] != "always"
                continue
            }
            guard let v = Double(kv[1].trimmingCharacters(in: .whitespaces)) else { continue }
            switch kv[0] {
            case "boost_db": boostDb = v
            case "mini_db": miniDb = v
            case "local_db": localDb = v
            case "mini_on": miniOn = v != 0
            case "pause_calls": pauseForCalls = v != 0
            case "local_delay_ms": delayMs = Int(v)
            case "autolevel": autoLevel = v != 0
            case "mini_ceiling_db": miniCeiling = v
            case "local_ceiling_db": localCeiling = v
            default: break
            }
        }
    }

    private func levelChanged() {
        guard !loading else { return }
        lastEdit = Date()
        saveWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.writeControl() }
        saveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: work)
    }

    private func writeControl() {
        // profile=2 tells dualaudio.sh these trims are for pinned hardware volume (older files get reset)
        let text = "profile=2\nmini_db=\(miniDb)\nlocal_db=\(localDb)\nboost_db=\(boostDb)\nlocal_delay_ms=\(delayMs)\nautolevel=\(autoLevel ? 1 : 0)\nlatency=\(latency)\ncapture=\(captureOnlyWhenPlaying ? "auto" : "always")\nroute=\(route)\nmini_ceiling_db=\(miniCeiling)\nlocal_ceiling_db=\(localCeiling)\nmini_on=\(miniOn ? 1 : 0)\npause_calls=\(pauseForCalls ? 1 : 0)\n"
        try? FileManager.default.createDirectory(at: controlURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? text.write(to: controlURL, atomically: true, encoding: .utf8)
    }

    /// Noise alternates between the two Macs (the sender reads this file and ends it itself after 30 s)
    func toggleComparing() {
        if comparing {
            stopComparing()
        } else if isOn {
            try? "alt".write(to: testURL, atomically: true, encoding: .utf8)
            comparing = true
        }
    }

    private func stopComparing() {
        try? FileManager.default.removeItem(at: testURL)
        comparing = false
    }

    private var autoSmooth: Double?
    private var limitHoldUntil = Date.distantPast
    private var limitHoldDb = 0.0

    /// The leveler's gain moves in fractions of a dB; show it to the dB, and change the figure only when it has
    /// really moved
    private func noteAuto(_ v: Double) {
        let smooth = autoSmooth.map { $0 * 0.8 + v * 0.2 } ?? v
        autoSmooth = smooth
        if abs(smooth - Double(autoShown)) >= 0.75 { autoShown = Int(smooth.rounded()) }
    }

    /// The limiter's depth is measured every quarter second; only a real reduction counts, and it stays up for 2 s
    private func noteLimit(_ v: Double) {
        let now = Date()
        if v < -2 {
            limitHoldDb = now < limitHoldUntil ? min(v, limitHoldDb) : v
            limitHoldUntil = now.addingTimeInterval(2)
        }
        let shown = now < limitHoldUntil ? limitHoldDb : 0
        if shown != limitShown { limitShown = shown }
    }

    /// Speaker protection preset: how loud a peak each speaker is asked for
    var protection: String {
        switch (miniCeiling, localCeiling) {
        case (-9, -6): return "soft"
        case (-6, -3): return "medium"
        case (-3, 0): return "loud"
        default: return ""
        }
    }

    // MARK: MacBook volume

    private func speakers() -> AudioDeviceID? {
        if let id = speakerID { return id }
        var a = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal,
                                           mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size)
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size, &ids)
        for id in ids {
            var ua = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceUID, mScope: kAudioObjectPropertyScopeGlobal,
                                                mElement: kAudioObjectPropertyElementMain)
            var uid: Unmanaged<CFString>?
            var usize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            if AudioObjectGetPropertyData(id, &ua, 0, nil, &usize, &uid) == noErr,
               (uid?.takeRetainedValue() as String?) == "BuiltInSpeakerDevice" {
                speakerID = id
                return id
            }
        }
        return nil
    }

    /// Follows the volume keys: reads the speakers' volume and mute while the panel is open
    func readSystemVolume() {
        guard let id = speakers() else { return }
        var volume = Float32(0)
        var size = UInt32(MemoryLayout<Float32>.size)
        var va = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyVolumeScalar, mScope: kAudioDevicePropertyScopeOutput,
                                            mElement: kAudioObjectPropertyElementMain)
        if AudioObjectGetPropertyData(id, &va, 0, nil, &size, &volume) == noErr, abs(Double(volume) - systemVolume) > 0.002 {
            readingVolume = true
            systemVolume = Double(volume)
            readingVolume = false
        }
        var muted = UInt32(0)
        var msize = UInt32(MemoryLayout<UInt32>.size)
        var ma = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyMute, mScope: kAudioDevicePropertyScopeOutput,
                                            mElement: kAudioObjectPropertyElementMain)
        if AudioObjectGetPropertyData(id, &ma, 0, nil, &msize, &muted) == noErr, (muted != 0) != systemMuted {
            systemMuted = muted != 0
        }
    }

    private func writeSystemVolume() {
        guard let id = speakers() else { return }
        var volume = Float32(max(0, min(1, systemVolume)))
        var va = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyVolumeScalar, mScope: kAudioDevicePropertyScopeOutput,
                                            mElement: kAudioObjectPropertyElementMain)
        AudioObjectSetPropertyData(id, &va, 0, nil, UInt32(MemoryLayout<Float32>.size), &volume)
        if systemMuted && systemVolume > 0 { setMuted(false) }
    }

    func setMuted(_ on: Bool) {
        guard let id = speakers() else { return }
        var muted = UInt32(on ? 1 : 0)
        var ma = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyMute, mScope: kAudioDevicePropertyScopeOutput,
                                            mElement: kAudioObjectPropertyElementMain)
        AudioObjectSetPropertyData(id, &ma, 0, nil, UInt32(MemoryLayout<UInt32>.size), &muted)
        systemMuted = on
    }

    /// The script keeps the pick for the next start and passes it on to the Mac mini
    func setLanguage(_ code: String) {
        guard let picked = Language(rawValue: code), picked != lang else { return }
        uiLanguage = picked
        lang = picked
        notice = nil                // texts already made are in the old language
        calibrationResult = nil
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in _ = self?.command(["language", code]) }
    }

    func setProtection(_ id: String) {
        switch id {
        case "soft": miniCeiling = -9; localCeiling = -6
        case "loud": miniCeiling = -3; localCeiling = 0
        default: miniCeiling = -6; localCeiling = -3
        }
    }

    private func readMeter() {
        readSystemVolume()
        comparing = FileManager.default.fileExists(atPath: testURL.path)
        guard let text = try? String(contentsOf: meterURL, encoding: .utf8) else { return }
        for line in text.split(separator: "\n") {
            let kv = line.split(separator: "=", maxSplits: 1)
            guard kv.count == 2 else { continue }
            if kv[0] == "holder" {
                let name = String(kv[1])
                if name != awakeHolder { awakeHolder = name }
                continue
            }
            if kv[0] == "persistent" {
                let name = String(kv[1])
                if name != persistentHolder { persistentHolder = name }
                continue
            }
            guard let v = Double(kv[1]) else { continue }
            switch kv[0] {
            case "peak_local_db": peakLocalDb = v
            case "peak_mini_db": peakMiniDb = v
            case "limit_db": noteLimit(v)
            case "level_db": noteAuto(v)
            case "master_db": masterDb = v
            case "capturing": capturing = v != 0
            case "call": inCall = v != 0
            case "elsewhere": elsewhere = v != 0
            default: break
            }
        }
    }

    // MARK: dualaudio.sh

    private func command(_ args: [String]) -> (Int32, String) {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = script
        process.arguments = args
        process.standardOutput = pipe
        process.standardError = Pipe()
        do {
            try process.run()
            process.waitUntilExit()
            return (process.terminationStatus, String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
        } catch {
            return (-1, "")
        }
    }

    private func parse(_ output: String) -> [String: String] {
        let first = output.split(separator: "\n").first ?? ""
        var fields: [String: String] = [:]
        for part in first.split(separator: " ") {
            let kv = part.split(separator: "=", maxSplits: 1)
            if kv.count == 2 { fields[String(kv[0])] = String(kv[1]) }
        }
        return fields
    }

    private func apply(_ f: [String: String]) {
        let sender = f["sender"] == "running"
        let receiver = f["mini_receiver"]
        miniOnline = receiver == "running"
        miniPaused = f["mini_paused"] == "1"
        miniAside = f["mini_aside"] == "1"
        miniInCall = f["mini_call"] == "1"
        if sender && receiver == "running" {
            phase = .on
        } else if sender {
            phase = .partial(receiver == "unreachable" ? tr("Mac mini недоступний у мережі", "The Mac mini cannot be reached") : tr("DualAudio на mini не запущено", "DualAudio is not running on the mini"))
        } else {
            phase = .off
        }

        // Was on when the Mac restarted (`off` removes the file, a shutdown does not): on again. More than once,
        // as the network may not be up yet right after a login
        if f["sender"] == "stopped" && !busy && Date() < resumeUntil && Date().timeIntervalSince(lastResume) > 30
            && FileManager.default.fileExists(atPath: NSHomeDirectory() + "/.dualaudio/keep") {
            lastResume = Date()
            DispatchQueue.main.async { [weak self] in self?.toggle() }
        }

        inCall = f["call"] == "1"
        elsewhere = f["elsewhere"] == "1"
        let holder = f["persistent"] ?? ""
        if holder != persistentHolder { persistentHolder = holder }
        let awake = (f["holder"] ?? "").replacingOccurrences(of: "+", with: ", ")
        if awake != awakeHolder { awakeHolder = awake }

        // A sender that died without cleaning up leaves the silent BlackHole as the Mac's output
        if f["leftover"] == "true" && !restoring {
            restoring = true
            DispatchQueue.global(qos: .utility).async { [weak self] in
                _ = self?.command(["restore"])
                DispatchQueue.main.async {
                    self?.restoring = false
                    self?.notice = tr("DualAudio несподівано завершився: звук MacBook повернуто", "DualAudio quit unexpectedly: the MacBook's sound is restored")
                }
            }
        }

        // Dropouts show up as growing counters in the receiver's log
        // A reading without counters (mini out of reach) is skipped: as zeroes, the next one looked like a jump
        if let underruns = Int(f["mini_underruns"] ?? ""), let late = Int(f["mini_late"] ?? "") {
            if let before = lastCounters, underruns > before.underruns || late > before.late + 50 {
                lastGlitch = Date()
            }
            lastCounters = (underruns: underruns, late: late)
        }
        glitchRecently = Date().timeIntervalSince(lastGlitch) < 60
    }

    func refresh() {
        guard !busy, !checking else { return }
        checking = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            let (_, output) = self.command(["status"])
            DispatchQueue.main.async {
                self.checking = false
                if !self.busy { self.apply(self.parse(output)) }
            }
        }
    }

    func toggle() {
        guard !busy else { return }
        busy = true
        notice = nil
        let turningOn = !isOn
        busyText = turningOn ? tr("Вмикаю…", "Switching on…") : tr("Вимикаю…", "Switching off…")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let (code, _) = self.command([turningOn ? "on" : "off"])
            Thread.sleep(forTimeInterval: 1)
            let (_, output) = self.command(["status"])
            DispatchQueue.main.async {
                self.busy = false
                self.lastCounters = nil
                self.apply(self.parse(output))
                if code != 0 || self.isOn != turningOn {
                    self.phase = .failed(turningOn ? tr("Не вдалося увімкнути DualAudio", "Could not switch DualAudio on") : tr("Не вдалося вимкнути DualAudio", "Could not switch DualAudio off"))
                }
            }
        }
    }

    /// Switches the latency mode on both Macs; a running system is restarted by the script (a few seconds)
    func setLatency(_ mode: String) {
        guard !busy, mode != latency else { return }
        busy = true
        notice = nil
        busyText = tr("Перемикаю режим…", "Changing the mode…")
        latency = mode
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let (code, _) = self.command(["latency", mode])
            Thread.sleep(forTimeInterval: 1)
            let (_, output) = self.command(["status"])
            DispatchQueue.main.async {
                self.busy = false
                self.lastEdit = .distantPast          // the script changed the delay too: take it from the file
                self.readControl()
                self.apply(self.parse(output))
                if code != 0 { self.notice = tr("Не вдалося перемкнути. Спробуйте ще раз", "Could not switch. Try again") }
            }
        }
    }

    /// Measures the two Macs with the MacBook's microphone and lines them up (about 20 s): `dualaudio.sh calibrate apply`
    func calibrate() {
        guard isOn, !busy, !calibrating else { return }
        calibrating = true
        calibrationResult = nil
        stopComparing()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let (_, output) = self.command(["calibrate", "apply"])
            var f: [String: String] = [:]
            for line in output.split(separator: "\n") {
                let kv = line.split(separator: "=", maxSplits: 1)
                if kv.count == 2 { f[String(kv[0])] = String(kv[1]) }
            }
            DispatchQueue.main.async {
                self.calibrating = false
                self.lastEdit = .distantPast             // the script changed the delay: take it from the file
                self.readControl()
                if f["ok"] == "1", let applied = f["applied_local_delay_ms"] {
                    let offset = Double(f["delay_offset_ms"] ?? "") ?? 0
                    let ms = String(format: "%.0f", abs(offset))
                    self.calibrationResult = offset >= 0
                        ? tr("Затримка \(applied) мс (mini відставав на \(ms) мс)", "Delay \(applied) ms (the mini was \(ms) ms behind)")
                        : tr("Затримка \(applied) мс (mini випереджав на \(ms) мс)", "Delay \(applied) ms (the mini was \(ms) ms ahead)")
                } else {
                    self.calibrationResult = calibrationFailure(f)
                }
            }
        }
    }

    func setLaunchAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            notice = nil
        } catch {
            notice = tr("Автозапуск не увімкнувся: \(error.localizedDescription)", "Could not set start at login: \(error.localizedDescription)")
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    #if SNAPSHOT
    static func sample(on: Bool) -> MenuModel {
        uiLanguage = CommandLine.arguments.contains("uk") ? .uk : .en
        let m = MenuModel()
        m.phase = on ? .on : .off
        m.miniOnline = on
        m.peakLocalDb = on ? -7.0 : -90
        m.peakMiniDb = on ? -9.5 : -90
        m.masterDb = on ? -24 : 0
        m.limitShown = 0
        m.launchAtLogin = true
        m.systemVolume = 0.56
        m.miniOn = !CommandLine.arguments.contains("minioff")
        m.calibrationResult = CommandLine.arguments.contains("result") ? tr("mini відставав на 3 мс, тепер 136 мс", "the mini was 3 ms behind, now 136 ms") : nil
        m.persistentHolder = CommandLine.arguments.contains("safari") ? "Safari" : ""
        m.awakeHolder = CommandLine.arguments.contains("holder") ? "Safari, systemsoundserverd" : ""
        m.inCall = CommandLine.arguments.contains("call")
        m.latency = CommandLine.arguments.contains("fast") ? "fast" : "safe"
        m.delayMs = m.latency == "fast" ? 35 : 166
        m.comparing = CommandLine.arguments.contains("compare")
        m.autoLevel = CommandLine.arguments.contains("auto")
        m.autoShown = -4
        m.elsewhere = CommandLine.arguments.contains("elsewhere")
        m.miniAside = CommandLine.arguments.contains("aside")
        m.miniPaused = CommandLine.arguments.contains("paused")
        m.miniInCall = CommandLine.arguments.contains("minicall")
        m.capturing = !(m.elsewhere || m.inCall || CommandLine.arguments.contains("waiting"))
        return m
    }
    #endif
}

// MARK: Pieces

func dbText(_ v: Double) -> String {
    let n = Int(v.rounded())
    let dB = tr("дБ", "dB")
    return n == 0 ? "0 \(dB)" : (n > 0 ? "+\(n) \(dB)" : "−\(-n) \(dB)")
}

struct LevelSlider: View {
    @Binding var value: Double
    let range: ClosedRange<Double>
    var step = 1.0
    var tint = Color.accentColor
    /// Only the knob moves, relative to where it is: a stray click on the track changes nothing
    var knobOnly = false
    var label = ""                              // read out by VoiceOver
    var spoken: (Double) -> String = { dbText($0) }
    @State private var grab: (x: Double, value: Double)?

    private func drag(x: Double, startX: Double, width: Double, fraction: Double) {
        let span: Double = width - 18
        let size: Double = range.upperBound - range.lowerBound
        var f: Double = (x - 9) / span
        if knobOnly {
            if grab == nil {
                let knobX: Double = 9 + span * fraction
                guard abs(startX - knobX) <= 16 else { return }
                grab = (startX, value)
            }
            guard let grab else { return }
            let start: Double = (grab.value - range.lowerBound) / size
            f = start + (x - grab.x) / span
        }
        f = min(1, max(0, f))
        let raw: Double = range.lowerBound + f * size
        let snapped: Double = (raw / step).rounded() * step
        if snapped != value { value = snapped }
    }

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let frac = (value - range.lowerBound) / (range.upperBound - range.lowerBound)
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.12)).frame(height: 6)
                Capsule().fill(tint).frame(width: 9 + (w - 18) * frac, height: 6)
                Circle()
                    .fill(Color.white)
                    .shadow(color: .black.opacity(0.3), radius: 2, y: 1)
                    .frame(width: 18, height: 18)
                    .offset(x: (w - 18) * frac)
            }
            .frame(height: 18)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { g in drag(x: Double(g.location.x), startX: Double(g.startLocation.x), width: Double(w), fraction: Double(frac)) }
                .onEnded { _ in grab = nil })
        }
        .frame(height: 18)
        .accessibilityElement()
        .accessibilityLabel(Text(label))
        .accessibilityValue(Text(spoken(value)))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: value = min(range.upperBound, value + step)
            case .decrement: value = max(range.lowerBound, value - step)
            @unknown default: break
            }
        }
    }
}

/// Peak meter from -60 dB to 0 dB
/// Peak meter, -60...0 dB. One calm colour; warm only near full scale
struct LevelMeter: View {
    let peakDb: Double
    let active: Bool
    var onAccent = false        // drawn on a filled tile

    var body: some View {
        GeometryReader { geo in
            let fraction = active ? min(1, max(0, (peakDb + 60) / 60)) : 0
            ZStack(alignment: .leading) {
                Capsule().fill(onAccent ? Color.white.opacity(0.28) : Color.primary.opacity(0.1))
                Capsule()
                    .fill(peakDb > -1.5 ? Color.red : (peakDb > -5 ? Color.orange : (onAccent ? Color.white : Color.accentColor)))
                    .frame(width: max(0, geo.size.width * fraction))
            }
        }
        .frame(height: 4)
        .animation(.linear(duration: 0.1), value: peakDb)
    }
}

/// One rounded group; rows inside are separated by hairlines
struct Plate<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) { content }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.primary.opacity(0.05)))
    }
}

struct Hairline: View {
    var body: some View { Rectangle().fill(Color.primary.opacity(0.08)).frame(height: 0.5).padding(.leading, 12) }
}

struct SwitchToggle: View {
    @Binding var isOn: Bool
    let label: String
    var onAccent = false

    var body: some View {
        Button { isOn.toggle() } label: {
            Capsule()
                .fill(isOn ? (onAccent ? Color.white.opacity(0.4) : Color.accentColor) : Color.primary.opacity(0.18))
                .frame(width: 34, height: 20)
                .overlay(alignment: isOn ? .trailing : .leading) {
                    Circle().fill(Color.white).shadow(color: .black.opacity(0.25), radius: 1.5, y: 1)
                        .frame(width: 16, height: 16).padding(2)
                }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(label))
        .accessibilityValue(Text(isOn ? tr("увімкнено", "on") : tr("вимкнено", "off")))
    }
}

/// A segmented control in the system's style: a track with a raised selected segment
struct Segmented: View {
    let options: [(id: String, title: String, symbol: String?)]
    let selection: String
    let onSelect: (String) -> Void

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options, id: \.id) { o in
                let chosen = selection == o.id
                Button { onSelect(o.id) } label: {
                    HStack(spacing: 5) {
                        if let symbol = o.symbol { Image(systemName: symbol).font(.system(size: 11, weight: .medium)) }
                        Text(o.title).font(.system(size: 12, weight: .medium))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                    .foregroundStyle(chosen ? Color.primary : Color.secondary)
                    .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(chosen ? Color(nsColor: .controlBackgroundColor) : Color.clear)
                        .shadow(color: .black.opacity(chosen ? 0.14 : 0), radius: 1.5, y: 0.5))
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(chosen ? .isSelected : [])
            }
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.primary.opacity(0.07)))
    }
}

struct PowerButton: View {
    let isOn: Bool
    let busy: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            if isOn || busy {
                ZStack {
                    Circle().fill(isOn ? Color.green : Color.primary.opacity(0.12))
                    if busy {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "power").font(.system(size: 14, weight: .semibold)).foregroundStyle(Color.white)
                    }
                }
                .frame(width: 32, height: 32)
            } else {
                // Off: a labelled button, so it is clear that this is where to start
                HStack(spacing: 5) {
                    Image(systemName: "power").font(.system(size: 12, weight: .semibold))
                    Text(tr("Увімкнути", "Switch on")).font(.system(size: 13, weight: .semibold))
                }
                .foregroundStyle(Color.white)
                .padding(.horizontal, 13)
                .frame(height: 32)
                .background(Capsule().fill(Color.accentColor))
            }
        }
        .buttonStyle(.plain)
        .disabled(busy)
        .help(isOn ? tr("Вимкнути DualAudio", "Switch DualAudio off") : tr("Увімкнути DualAudio", "Switch DualAudio on"))
    }
}

// MARK: Panel

/// The panel's own height, so it can scroll when the screen is too short for it
struct PanelHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

struct MenuView: View {
    @ObservedObject var m: MenuModel
    var quit: () -> Void = {}
    var scrollable = true
    @State private var moreOpen: Bool
    @State private var contentHeight: CGFloat = 0

    init(m: MenuModel, quit: @escaping () -> Void = {}, scrollable: Bool = true, startOpen: Bool? = nil) {
        self.m = m
        self.quit = quit
        self.scrollable = scrollable
        _moreOpen = State(initialValue: startOpen ?? UserDefaults.standard.bool(forKey: "moreOpen"))
    }

    // MARK: What is going on

    private var miniTakesPart: Bool { m.miniOn && m.miniOnline && !m.miniPaused && !m.miniAside && !m.miniInCall }
    /// Headphones or a call on the MacBook: DualAudio leaves the sound alone
    private var steppedAside: Bool { m.elsewhere || m.inCall }
    /// Nothing to play: the capture sleeps, or listens to an app that is silent
    private var quiet: Bool { !m.capturing || !m.awakeHolder.isEmpty }
    /// Both Macs are in: the mini's level and the test sounds mean something
    private var canTest: Bool { m.isOn && miniTakesPart && !steppedAside }

    private var statusLine: (text: String, color: Color) {
        if m.busy { return (m.busyText, .orange) }
        switch m.phase {
        case .checking: return (tr("Перевіряю…", "Checking…"), .gray)
        case .off: return (tr("Вимкнено", "Off"), .gray)
        case .on:
            if m.elsewhere { return (tr("Інший вихід: DualAudio чекає", "Other output: DualAudio waits"), .orange) }
            if m.inCall { return (tr("Дзвінок: лише MacBook", "Call: MacBook only"), .orange) }
            if !miniTakesPart { return (tr("Лише MacBook", "MacBook only"), m.miniOn ? .orange : .green) }
            if m.capturing && !m.awakeHolder.isEmpty {
                let names = m.awakeHolder.components(separatedBy: ", ")
                let who = names.count == 1 ? tr("\(names[0]) тримає звук", "\(names[0]) holds audio") : tr("\(names[0]) та ще \(names.count - 1)", "\(names[0]) and \(names.count - 1) more")
                return (tr("Слухає: \(who)", "Listening: \(who)"), .green)
            }
            if !m.capturing { return (tr("Чекає на звук", "Waiting for sound"), .green) }
            return (tr("Грає на обох Mac", "Playing on both Macs"), .green)
        case .partial(let why): return (why, .orange)
        case .failed(let why): return (why, .red)
        }
    }

    /// What to do to get the sound back on both Macs, when there is something to say
    private var hint: String? {
        guard m.isOn else { return nil }
        if m.elsewhere { return tr("Виберіть динаміки MacBook у меню «Звук», і DualAudio повернеться сам.", "Choose the MacBook speakers in the Sound menu and DualAudio comes back by itself.") }
        if m.inCall { return tr("Mac mini повернеться сам після дзвінка.", "The Mac mini comes back after the call.") }
        guard m.miniOn else { return nil }
        if m.miniInCall { return tr("Mac mini повернеться сам після дзвінка на ньому.", "The Mac mini comes back after its call.") }
        if m.miniPaused { return tr("Щоб повернути Mac mini, відкрийте на ньому значок DualAudio і натисніть «Увімкнути тут».", "To bring the Mac mini back, open the DualAudio icon there and choose “Switch on here”.") }
        if !m.miniOnline { return tr("Перевірте, що Mac mini увімкнений і в тій самій мережі.", "Check that the Mac mini is on and on the same network.") }
        if m.miniAside { return tr("Щоб повернути Mac mini, відкрийте на ньому значок DualAudio і натисніть «Грати тут».", "To bring the Mac mini back, open the DualAudio icon there and choose “Play here”.") }
        if m.glitchRecently { return tr("Були пропуски звуку: перевірте Wi-Fi.", "The sound dropped out: check the Wi-Fi.") }
        return nil
    }

    private var panel: some View {
        VStack(spacing: 10) {
            header
            devices
            if let hint { note(hint).padding(.horizontal, 4) }
            if m.isOn && !m.persistentHolder.isEmpty && m.captureOnlyWhenPlaying { persistentBanner }
            volumePlate
            moreSection
            footer
        }
        .padding(14)
        .frame(width: 340)
    }

    var body: some View {
        if scrollable {
            // Scrolls only when the screen is shorter than the panel
            let limit = (NSScreen.main?.visibleFrame.height ?? 800) - 60
            ScrollView(.vertical, showsIndicators: false) {
                panel.background(GeometryReader { Color.clear.preference(key: PanelHeightKey.self, value: $0.size.height) })
            }
            .frame(width: 340, height: contentHeight == 0 ? min(440, limit) : min(contentHeight, limit))
            .onPreferenceChange(PanelHeightKey.self) { contentHeight = $0 }
        } else {
            panel
        }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text("DualAudio").font(.system(size: 17, weight: .bold, design: .rounded))
                HStack(spacing: 5) {
                    Circle().fill(statusLine.color).frame(width: 7, height: 7)
                    Text(statusLine.text).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            PowerButton(isOn: m.isOn, busy: m.busy) { m.toggle() }
        }
        .padding(.horizontal, 4)
    }

    // MARK: The two Macs

    /// Where the sound goes, seen at a glance: a tile is filled while its Mac plays, tinted while it waits for sound,
    /// and grey while it takes no part
    private enum TileState { case playing, ready, out }

    private var devices: some View {
        HStack(spacing: 8) {
            tile("MacBook", "laptopcomputer", macBook.state, macBook.text, peakDb: m.peakLocalDb, warn: m.isOn && m.elsewhere) { EmptyView() }
            tile("Mac mini", "macmini", mini.state, mini.text, peakDb: m.peakMiniDb,
                 warn: m.isOn && m.miniOn && (m.miniPaused || !m.miniOnline || m.miniAside || m.miniInCall)) {
                SwitchToggle(isOn: $m.miniOn, label: tr("Грати на Mac mini", "Play on the Mac mini"), onAccent: mini.state == .playing)
            }
        }
    }

    private var macBook: (state: TileState, text: String) {
        if !m.isOn { return (.out, tr("Не грає", "Not playing")) }
        if m.elsewhere { return (.out, tr("Інший вихід", "Other output")) }
        if m.inCall { return (.playing, tr("Дзвінок", "Call")) }
        if !miniTakesPart { return (.playing, tr("Напряму", "Direct")) }
        return quiet ? (.ready, tr("Чекає на звук", "Waiting")) : (.playing, tr("Грає", "Playing"))
    }

    private var mini: (state: TileState, text: String) {
        if !m.isOn { return (.out, tr("Не грає", "Not playing")) }
        if !m.miniOn { return (.out, tr("Ви вимкнули", "Off by you")) }
        if m.miniPaused { return (.out, tr("Вимкнено там", "Off over there")) }
        if m.miniInCall { return (.out, tr("Дзвінок", "Call")) }
        if !m.miniOnline { return (.out, tr("Немає зв’язку", "Not connected")) }
        if m.miniAside { return (.out, tr("Інший вихід", "Other output")) }
        if steppedAside { return (.out, tr("Чекає", "Waiting")) }
        return quiet ? (.ready, tr("Чекає на звук", "Waiting")) : (.playing, tr("Грає", "Playing"))
    }

    private func tile<Corner: View>(_ name: String, _ symbol: String, _ state: TileState, _ caption: String,
                                    peakDb: Double, warn: Bool, @ViewBuilder corner: () -> Corner) -> some View {
        let lit = state == .playing
        let fill = lit ? Color.accentColor : (state == .ready ? Color.accentColor.opacity(0.16) : Color.primary.opacity(0.06))
        let glyph = lit ? Color.white : (state == .ready ? Color.accentColor : Color.secondary)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top) {
                Image(systemName: symbol).font(.system(size: 24)).foregroundStyle(glyph).frame(height: 28)
                Spacer(minLength: 0)
                corner()
            }
            .padding(.bottom, 14)
            Text(name).font(.system(size: 14, weight: .semibold)).foregroundStyle(lit ? Color.white : Color.primary)
            HStack(spacing: 4) {
                if warn { Circle().fill(Color.orange).frame(width: 6, height: 6) }
                Text(caption).font(.system(size: 12)).foregroundStyle(lit ? Color.white.opacity(0.85) : Color.secondary).lineLimit(1)
            }
            .padding(.top, 1)
            LevelMeter(peakDb: peakDb, active: lit, onAccent: lit).padding(.top, 10)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(fill))
        .animation(.easeInOut(duration: 0.2), value: fill)
    }

    // MARK: Volume

    private var volumePlate: some View {
        Plate {
            VStack(alignment: .leading, spacing: 8) {
                sliderTitle(tr("Гучність", "Volume"), "\(Int((m.systemVolume * 100).rounded()))%")
                HStack(spacing: 8) {
                    Button { m.setMuted(!m.systemMuted) } label: {
                        Image(systemName: m.systemMuted || m.systemVolume == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill")
                            .font(.system(size: 14))
                            .foregroundStyle(m.systemMuted ? Color.secondary : Color.primary)
                            .frame(width: 22)
                    }
                    .buttonStyle(.plain)
                    .help(m.systemMuted ? tr("Увімкнути звук", "Unmute") : tr("Вимкнути звук", "Mute"))
                    .accessibilityLabel(Text(m.systemMuted ? tr("Увімкнути звук", "Unmute") : tr("Вимкнути звук", "Mute")))
                    LevelSlider(value: $m.systemVolume, range: 0...1, step: 0.01, label: tr("Гучність", "Volume"),
                                spoken: { "\(Int(($0 * 100).rounded()))%" })
                        .opacity(m.systemMuted ? 0.4 : 1)
                }
                // The slider is the built-in speakers' own volume: it does nothing to headphones
                .disabled(m.isOn && m.elsewhere)
                .opacity(m.isOn && m.elsewhere ? 0.4 : 1)
                if m.isOn && m.elsewhere { note(tr("Зараз звук в іншому виході: гучність змінюйте клавішами.", "The sound is on another output: use the volume keys.")) }
                if m.isOn && m.limitShown < 0 {
                    note(tr("Звук упирається в межу динаміків: зменште підсилення в налаштуваннях.", "The speakers are at their limit: lower the boost in Settings.")).foregroundStyle(Color.orange)
                }
            }
            .padding(12)
            if canTest {                  // the level of a Mac that is not playing changes nothing
                Hairline()
                VStack(alignment: .leading, spacing: 8) {
                    sliderTitle(tr("Mac mini тихіше чи гучніше", "Mac mini quieter or louder"), dbText(m.miniDb))
                    LevelSlider(value: $m.miniDb, range: -12...6, knobOnly: true, label: tr("Гучність Mac mini", "Mac mini volume"))
                }
                .padding(12)
            }
        }
    }

    private func sliderTitle(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title).font(.system(size: 13, weight: .medium))
            Spacer()
            Text(value).font(.system(size: 13, weight: .medium, design: .rounded)).monospacedDigit().foregroundStyle(.secondary)
        }
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var persistentBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.circle.fill").foregroundStyle(Color.orange)
            Text(tr("\(m.persistentHolder) тримає звук відкритим: на mini його може не бути", "\(m.persistentHolder) keeps audio open: the mini may not get it"))
                .font(.system(size: 11))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button(tr("Слухати завжди", "Always listen")) { m.captureOnlyWhenPlaying = false }
                .buttonStyle(.plain)
                .font(.system(size: 11, weight: .semibold))
                .padding(.horizontal, 9).padding(.vertical, 4)
                .background(Capsule().fill(Color.orange.opacity(0.2)))
                .help(tr("Інші програми можуть сприйняти це як дзвінок", "Other apps may take this for a call"))
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.orange.opacity(0.1)))
    }

    // MARK: Settings

    private var moreSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                withAnimation(.easeInOut(duration: 0.18)) { moreOpen.toggle() }
                UserDefaults.standard.set(moreOpen, forKey: "moreOpen")
            } label: {
                HStack(spacing: 6) {
                    Text(tr("Налаштування", "Settings")).font(.system(size: 13, weight: .medium))
                    Spacer()
                    Image(systemName: "chevron.down")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(moreOpen ? 180 : 0))
                }
                .padding(.horizontal, 4).padding(.vertical, 2)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if moreOpen {
                group(tr("Звук", "Sound")) { soundSettings }
                group(tr("Синхронізація", "Sync")) { syncSettings }
                group(tr("Поведінка", "Behaviour")) { behaviourSettings }
            }
        }
    }

    private func group<Content: View>(_ title: String, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary).padding(.leading, 12)
            Plate { content() }
        }
    }

    @ViewBuilder private var soundSettings: some View {
        labelled(tr("Підсилення понад максимум", "Boost past maximum"), dbText(m.boostDb)) {
            LevelSlider(value: $m.boostDb, range: 0...12, tint: .orange, knobOnly: true, label: tr("Підсилення понад максимум", "Boost past maximum"))
        }
        Hairline()
        switchRow(tr("Вирівнювання гучності", "Loudness leveling"),
                  m.autoLevel && m.isOn ? tr("Зараз \(dbText(Double(m.autoShown))): тихе гучніше, гучне тихіше", "Now \(dbText(Double(m.autoShown))): quiet up, loud down") : tr("Фільми й треки на одному рівні", "Films and tracks at one level"),
                  $m.autoLevel)
        Hairline()
        labelled(tr("Межа динаміків", "Speaker limit")) {
            Segmented(options: [("soft", tr("М’яко", "Soft"), nil), ("medium", tr("Середньо", "Medium"), nil), ("loud", tr("Гучно", "Loud"), nil)],
                      selection: m.protection) { m.setProtection($0) }
        }
        Hairline()
        actionRow(tr("Порівняти гучність", "Compare loudness"), tr("Шум по черзі, до 30 с", "Noise in turns, up to 30 s")) {
            capsuleButton(m.comparing ? tr("Стоп", "Stop") : tr("Порівняти", "Compare"), m.comparing ? "stop.fill" : "waveform",
                          enabled: canTest || m.comparing) { m.toggleComparing() }
        }
    }

    @ViewBuilder private var syncSettings: some View {
        actionRow(tr("Підлаштувати затримку", "Adjust the delay"),
                  m.calibrationResult ?? (m.calibrating ? tr("Триває вимірювання, близько 20 с: тиша, нічого не чіпайте", "Measuring, about 20 s: keep quiet, touch nothing")
                                                        : tr("Мікрофон MacBook сам знайде зсув", "The MacBook's microphone finds the offset"))) {
            capsuleButton(m.calibrating ? tr("Замір", "Measuring") : tr("Підлаштувати", "Adjust"), "ear", enabled: canTest && !m.calibrating) { m.calibrate() }
        }
        Hairline()
        labelled(tr("Зв’язок із Mac mini", "Link to the Mac mini")) {
            Segmented(options: [("safe", "Wi-Fi", "wifi"), ("fast", tr("Кабель", "Cable"), "cable.connector")],
                      selection: m.latency) { m.setLatency($0) }
                .opacity(m.busy ? 0.5 : 1)
        }
        Hairline()
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(tr("Зсув MacBook", "MacBook offset")).font(.system(size: 13))
                Text(tr("Відставання від відео ≈ \(lagMs) мс", "Behind the picture ≈ \(lagMs) ms")).font(.system(size: 11)).foregroundStyle(.secondary)
            }
            Spacer()
            stepper
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
    }

    @ViewBuilder private var behaviourSettings: some View {
        switchRow(tr("Пауза під час дзвінків", "Pause during calls"),
                  tr("Meet, Zoom, FaceTime: звук лише на MacBook, без затримки й відлуння", "Meet, Zoom, FaceTime: MacBook only, no delay or echo"), $m.pauseForCalls)
        Hairline()
        switchRow(tr("Не виглядати як дзвінок", "Do not look like a call"), m.captureOnlyWhenPlaying ? tr("Слухає, лише коли щось грає", "Listens only while something plays")
                                                                     : tr("Слухає завжди: інші програми можуть сприйняти це як дзвінок", "Always listens: other apps may take this for a call"),
                  $m.captureOnlyWhenPlaying)
        Hairline()
        switchRow(tr("Запускати під час входу", "Start at login"), nil, Binding(get: { m.launchAtLogin }, set: { m.setLaunchAtLogin($0) }))
        Hairline()
        labelled(tr("Мова", "Language")) {
            Segmented(options: [("uk", "Українська", nil), ("en", "English", nil)],
                      selection: m.lang.rawValue) { m.setLanguage($0) }
        }
    }

    private var lagMs: Int { m.delayMs + 35 }

    private func actionRow<Action: View>(_ title: String, _ subtitle: String, @ViewBuilder _ action: () -> Action) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13))
                Text(subtitle).font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 6)
            action()
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
    }

    private func capsuleButton(_ title: String, _ symbol: String, enabled: Bool, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: symbol).font(.system(size: 11))
                Text(title).font(.system(size: 12, weight: .medium))
            }
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(Capsule().fill(Color.primary.opacity(0.09)))
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.45)
    }

    private func labelled<Content: View>(_ title: String, _ value: String? = nil, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title).font(.system(size: 13))
                Spacer()
                if let value { Text(value).font(.system(size: 12, weight: .medium, design: .rounded)).monospacedDigit().foregroundStyle(.secondary) }
            }
            content()
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
    }

    private func switchRow(_ title: String, _ subtitle: String?, _ isOn: Binding<Bool>) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13))
                if let subtitle { Text(subtitle).font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            }
            Spacer(minLength: 6)
            SwitchToggle(isOn: isOn, label: title)
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
    }

    private var stepper: some View {
        HStack(spacing: 0) {
            Button { m.delayMs = max(0, m.delayMs - 5) } label: { Image(systemName: "minus").frame(width: 26, height: 24) }
                .accessibilityLabel(Text(tr("Менший зсув", "Less offset")))
            Text("\(m.delayMs) " + tr("мс", "ms"))
                .font(.system(size: 12, weight: .medium, design: .rounded))
                .monospacedDigit()
                .frame(width: 58)
            Button { m.delayMs = min(500, m.delayMs + 5) } label: { Image(systemName: "plus").frame(width: 26, height: 24) }
                .accessibilityLabel(Text(tr("Більший зсув", "More offset")))
        }
        .buttonStyle(.plain)
        .background(Capsule().fill(Color.primary.opacity(0.08)))
    }

    // MARK: Footer

    private var footer: some View {
        VStack(spacing: 4) {
            if let notice = m.notice { note(notice).foregroundStyle(Color.orange) }
            HStack {
                Button(tr("Вийти", "Quit"), action: quit)
                    .buttonStyle(.plain)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Spacer()
                Text("v2.5").font(.system(size: 10)).foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 4)
    }
}

// MARK: App

#if SNAPSHOT
MainActor.assumeIsolated {
    let args = CommandLine.arguments
    let dark = args.contains("dark")
    let view = MenuView(m: MenuModel.sample(on: !args.contains("off")), scrollable: false, startOpen: args.contains("open"))
        .background(Color(nsColor: dark ? NSColor(white: 0.16, alpha: 1) : NSColor(white: 0.95, alpha: 1)))
        .environment(\.colorScheme, dark ? .dark : .light)
    // "appkit" renders through a real NSHostingView, as the popover does; the default uses ImageRenderer
    var pngData: Data?
    if args.contains("appkit") {
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(origin: .zero, size: host.fittingSize)
        host.layoutSubtreeIfNeeded()
        if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
            host.cacheDisplay(in: host.bounds, to: rep)
            pngData = rep.representation(using: .png, properties: [:])
        }
    } else {
        let renderer = ImageRenderer(content: view)
        renderer.scale = 2
        if let image = renderer.nsImage, let tiff = image.tiffRepresentation {
            pngData = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:])
        }
    }
    if let png = pngData {
        try? png.write(to: URL(fileURLWithPath: args[1]))
        print("wrote \(args[1])")
    } else {
        print("render failed")
    }
}
#else
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private let model = MenuModel()
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let popover = NSPopover()
    private var iconWatcher: AnyCancellable?
    private var asideWatcher: AnyCancellable?
    private let warnDot = NSView()

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        let hosting = NSHostingController(rootView: MenuView(m: model, quit: { NSApp.terminate(nil) }))
        hosting.sizingOptions = [.preferredContentSize]
        popover.contentViewController = hosting
        popover.behavior = .transient
        popover.delegate = self

        statusItem.button?.target = self
        statusItem.button?.action = #selector(togglePanel)
        warnDot.wantsLayer = true
        warnDot.layer?.backgroundColor = NSColor.systemOrange.cgColor
        warnDot.layer?.cornerRadius = 3
        warnDot.isHidden = true
        warnDot.translatesAutoresizingMaskIntoConstraints = false
        if let button = statusItem.button {
            button.addSubview(warnDot)
            NSLayoutConstraint.activate([
                warnDot.widthAnchor.constraint(equalToConstant: 6), warnDot.heightAnchor.constraint(equalToConstant: 6),
                warnDot.trailingAnchor.constraint(equalTo: button.trailingAnchor, constant: -3),
                warnDot.topAnchor.constraint(equalTo: button.topAnchor, constant: 3),
            ])
        }
        // $phase publishes the new value before it is stored, so the icon follows the values it is handed.
        // The orange dot says: an app keeps its audio open, and the sleeping capture will not send it to the Mac mini.
        iconWatcher = Publishers.CombineLatest4(model.$phase, model.$persistentHolder, model.$captureOnlyWhenPlaying, model.$lang)
            .map { phase, holder, auto, lang -> (Bool, Bool, Language) in
                var on = false
                switch phase {
                case .on, .partial: on = true
                default: break
                }
                return (on, on && auto && !holder.isEmpty, lang)
            }
            .removeDuplicates { $0 == $1 }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] on, warning, _ in self?.updateIcon(on: on, warning: warning) }
        asideWatcher = Publishers.CombineLatest3(model.$phase, model.$elsewhere, model.$inCall)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] phase, elsewhere, inCall in
                var on = false
                if case .on = phase { on = true }
                self?.statusItem.button?.appearsDisabled = on && (elsewhere || inCall)
            }
        updateIcon(on: false, warning: false)
        model.start()
    }

    private func updateIcon(on: Bool, warning: Bool) {
        warnDot.isHidden = !warning
        let image = NSImage(systemSymbolName: on ? "hifispeaker.2.fill" : "hifispeaker.2",
                            accessibilityDescription: "DualAudio")
        image?.isTemplate = true
        statusItem.button?.image = image
        statusItem.button?.toolTip = warning ? tr("DualAudio: звук Safari може не йти на mini (панель: «Слухати завжди»)", "DualAudio: Safari's sound may not reach the mini (panel: “Always listen”)")
            : (on ? tr("DualAudio увімкнено", "DualAudio is on") : tr("DualAudio вимкнено", "DualAudio is off"))
    }

    @objc private func togglePanel() {
        guard let button = statusItem.button else { return }
        if popover.isShown {
            popover.performClose(nil)
        } else {
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            NSApp.activate()
            model.setPanelVisible(true)
        }
    }

    func popoverDidClose(_ notification: Notification) {
        model.setPanelVisible(false)
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
#endif
