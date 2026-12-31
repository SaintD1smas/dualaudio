import AudioToolbox
import CoreAudio
import Darwin
import Foundation

// System audio tap: everything this Mac plays except Screen Sharing's audio helper and this process.
// Screen Sharing sends the Mac mini's audio back to this Mac; leaving that audio out of the tap is
// what breaks the feedback loop. Needs the System Audio Recording permission for the launching app.

final class SystemTap {
    let tapID: AudioObjectID
    let aggregateID: AudioObjectID
    let description: CATapDescription
    var excluded: Set<AudioObjectID>
    let speakersUID: String
    // A second tap that only mutes Screen Sharing's audio on this Mac, and the device that holds it (see createMuteTap)
    var muteTapID = AudioObjectID(kAudioObjectUnknown)
    var muteAggregateID = AudioObjectID(kAudioObjectUnknown)
    var muteDescription: CATapDescription?
    var muted: Set<AudioObjectID> = []

    init(tapID: AudioObjectID, aggregateID: AudioObjectID, description: CATapDescription, excluded: Set<AudioObjectID>,
         speakersUID: String) {
        self.tapID = tapID
        self.aggregateID = aggregateID
        self.description = description
        self.excluded = excluded
        self.speakersUID = speakersUID
    }
}

var systemTapGlobal: SystemTap?

/// One event line of the sender's log, with the time: a log of hours cannot be read afterwards without it
func logLine(_ text: String) {
    var seconds = time(nil)
    var parts = tm()
    localtime_r(&seconds, &parts)
    print(String(format: "%02d:%02d:%02d ", parts.tm_hour, parts.tm_min, parts.tm_sec) + text)
    fflush(stdout)
}

func processObjectList() -> [AudioObjectID] {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList,
                                          mScope: kAudioObjectPropertyScopeGlobal,
                                          mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size)
    var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
    AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids)
    return ids
}

func processPIDOf(_ o: AudioObjectID) -> pid_t {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyPID,
                                          mScope: kAudioObjectPropertyScopeGlobal,
                                          mElement: kAudioObjectPropertyElementMain)
    var p: pid_t = 0
    var size = UInt32(MemoryLayout<pid_t>.size)
    AudioObjectGetPropertyData(o, &addr, 0, nil, &size, &p)
    return p
}

/// What a process is, asked once per process: its pid and bundle id never change, and every question is a round trip
/// to the audio server. An answer without a bundle id (a plain executable, or a helper still registering) is asked
/// again after 5 s, so a Screen Sharing helper that was not named yet is not left off the exclusion list for good.
/// Entries of processes that are gone are dropped by `forgetProcesses`.
var processInfo: [AudioObjectID: (pid: pid_t, bundle: String, asked: Double)] = [:]

func info(_ o: AudioObjectID) -> (pid: pid_t, bundle: String) {
    let now = Date().timeIntervalSinceReferenceDate
    if let known = processInfo[o], !known.bundle.isEmpty || now - known.asked < 5 { return (known.pid, known.bundle) }
    let made = (pid: processPIDOf(o), bundle: processBundleOf(o), asked: now)
    processInfo[o] = made
    return (made.pid, made.bundle)
}

func forgetProcesses(except alive: Set<AudioObjectID>) {
    processInfo = processInfo.filter { alive.contains($0.key) }
}

func processBundleOf(_ o: AudioObjectID) -> String {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyBundleID,
                                          mScope: kAudioObjectPropertyScopeGlobal,
                                          mElement: kAudioObjectPropertyElementMain)
    var s: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    guard AudioObjectGetPropertyData(o, &addr, 0, nil, &size, &s) == noErr, let v = s else { return "" }
    return v.takeRetainedValue() as String
}

func deviceUIDOf(_ id: AudioDeviceID) -> String {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceUID,
                                          mScope: kAudioObjectPropertyScopeGlobal,
                                          mElement: kAudioObjectPropertyElementMain)
    var s: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &s) == noErr, let v = s else { return "" }
    return v.takeRetainedValue() as String
}

/// Screen Sharing's audio helpers: they play the Mac mini's sound back on this Mac
func isScreenSharingAudio(bundle: String) -> Bool {
    let b = bundle.lowercased()
    return b.contains("avconferenced") || b.contains("screensharing") || b.contains("ssagent") || b.contains("sspasteboard")
}

/// The processes the tap must leave out: this one, and Screen Sharing's audio helpers
func isExcludedFromTap(bundle: String, pid: pid_t, me: pid_t) -> Bool {
    pid == me || isScreenSharingAudio(bundle: bundle)
}

func processIsRunningOutput(_ o: AudioObjectID) -> Bool {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyIsRunningOutput,
                                          mScope: kAudioObjectPropertyScopeGlobal,
                                          mElement: kAudioObjectPropertyElementMain)
    var running: UInt32 = 0
    var size = UInt32(MemoryLayout<UInt32>.size)
    return AudioObjectGetPropertyData(o, &addr, 0, nil, &size, &running) == noErr && running != 0
}

func processIsRunningInput(_ o: AudioObjectID) -> Bool {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyIsRunningInput,
                                          mScope: kAudioObjectPropertyScopeGlobal,
                                          mElement: kAudioObjectPropertyElementMain)
    var running: UInt32 = 0
    var size = UInt32(MemoryLayout<UInt32>.size)
    return AudioObjectGetPropertyData(o, &addr, 0, nil, &size, &running) == noErr && running != 0
}

/// True when a process other than this one and Screen Sharing has audio output running
func someoneIsPlaying() -> Bool {
    let me = getpid()
    for o in processObjectList() where processIsRunningOutput(o) {
        if !isExcludedFromTap(bundle: info(o).bundle, pid: info(o).pid, me: me) { return true }
    }
    return false
}

func excludedProcessObjects() -> [AudioObjectID] {
    let me = getpid()
    return processObjectList().filter { isExcludedFromTap(bundle: info($0).bundle, pid: info($0).pid, me: me) }
}

func screenSharingProcessObjects() -> [AudioObjectID] {
    processObjectList().filter { isScreenSharingAudio(bundle: info($0).bundle) }
}

/// Sets the process list of a live tap
@discardableResult
func setTapProcesses(_ tapID: AudioObjectID, _ description: CATapDescription, _ processes: [AudioObjectID]) -> OSStatus {
    description.processes = processes
    var address = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyDescription,
                                             mScope: kAudioObjectPropertyScopeGlobal,
                                             mElement: kAudioObjectPropertyElementMain)
    var ref = Unmanaged.passUnretained(description)
    return withUnsafeMutablePointer(to: &ref) {
        AudioObjectSetPropertyData(tapID, &address, 0, nil, UInt32(MemoryLayout<Unmanaged<CATapDescription>>.size), $0)
    }
}

/// Screen Sharing's audio is not captured (that would loop), yet with the speakers as the output it would play
/// on this Mac: the Mac mini's sound coming back about 200 ms late, an echo (measured: louder at the microphone than
/// the Mac mini's own sound). A `.muted` tap on those processes silences them, but only once an aggregate device holds
/// it: the tap alone mutes nothing, whatever its status says (measured at the microphone, macOS 15). The device is
/// never started: a tap that is read is audio input, which meeting detectors take for a call.
func createMuteTap(for processes: [AudioObjectID], speakersUID: String)
    -> (id: AudioObjectID, aggregateID: AudioObjectID, description: CATapDescription)? {
    guard !processes.isEmpty else { return nil }
    let desc = CATapDescription(stereoMixdownOfProcesses: processes)
    desc.isPrivate = true
    desc.muteBehavior = .muted
    var id = AudioObjectID(kAudioObjectUnknown)
    guard AudioHardwareCreateProcessTap(desc, &id) == noErr else { return nil }
    let dict: [String: Any] = [
        kAudioAggregateDeviceNameKey: "DualAudio Mute",
        kAudioAggregateDeviceUIDKey: "com.dualaudio.mute.\(UUID().uuidString)",
        kAudioAggregateDeviceIsPrivateKey: true,
        kAudioAggregateDeviceMainSubDeviceKey: speakersUID,
        kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: speakersUID]],
        kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: desc.uuid.uuidString,
                                           kAudioSubTapDriftCompensationKey: true]],
    ]
    var aggregate = AudioObjectID(kAudioObjectUnknown)
    guard AudioHardwareCreateAggregateDevice(dict as CFDictionary, &aggregate) == noErr else {
        AudioHardwareDestroyProcessTap(id)
        return nil
    }
    return (id, aggregate, desc)
}

func destroyMuteTap(_ t: SystemTap) {
    guard t.muteTapID != AudioObjectID(kAudioObjectUnknown) else { return }
    AudioHardwareDestroyAggregateDevice(t.muteAggregateID)
    AudioHardwareDestroyProcessTap(t.muteTapID)
    t.muteAggregateID = AudioObjectID(kAudioObjectUnknown)
    t.muteTapID = AudioObjectID(kAudioObjectUnknown)
    t.muteDescription = nil
}

/// Mutes Screen Sharing's audio on this Mac, or lets it play again. The tap dies with this process, so a crashed
/// sender mutes nothing.
func setSharingMuted(_ t: SystemTap, _ on: Bool) {
    let sharing = on ? screenSharingProcessObjects() : []
    guard Set(sharing) != t.muted else { return }
    var status = noErr
    if sharing.isEmpty {
        destroyMuteTap(t)
    } else if let desc = t.muteDescription {
        status = setTapProcesses(t.muteTapID, desc, sharing)
    } else if let created = createMuteTap(for: sharing, speakersUID: t.speakersUID) {
        t.muteTapID = created.id
        t.muteAggregateID = created.aggregateID
        t.muteDescription = created.description
    } else {
        status = -1
    }
    logLine("screen sharing mute tap: \(t.muted.count) -> \(sharing.count) process objects, status \(status)")
    if status == noErr { t.muted = Set(sharing) }
}

/// Screen Sharing's audio helper shows up when a session starts or reconnects, usually after the sender has
/// started. Until it is on the exclusion list, the Mac mini's sound coming back through Screen Sharing is captured
/// again and sent out again: a loop that becomes an echo, then a howl. The tap's description can be changed on
/// a live tap, so the list is refreshed about once a second and no restart is needed.
func refreshTapExclusions(_ t: SystemTap) {
    let now = excludedProcessObjects()
    if Set(now) != t.excluded {
        let status = setTapProcesses(t.tapID, t.description, now)
        let added = Set(now).subtracting(t.excluded).map { processBundleOf($0) }
        logLine("tap exclusions \(t.excluded.count) -> \(now.count) process objects, added \(added), status \(status)")
        if status == noErr { t.excluded = Set(now) }
    }
}

func createSystemTap(speakersUID: String) -> SystemTap? {
    let excluded = excludedProcessObjects()
    let desc = CATapDescription(stereoGlobalTapButExcludeProcesses: excluded)
    desc.isPrivate = true
    // Muted while the tap is read: a tapped app then no longer plays on its own device. Apps that opened the built-in
    // speakers directly (a browser tab started before DualAudio, say) would otherwise be heard twice, at once and
    // 125 ms later through the sender: an echo. While the capture sleeps nothing reads the tap and apps play as
    // usual, so no sound is ever lost. The tap dies with the sender, which unmutes everything.
    desc.muteBehavior = .mutedWhenTapped
    var tapID = AudioObjectID(kAudioObjectUnknown)
    guard AudioHardwareCreateProcessTap(desc, &tapID) == noErr else { return nil }

    let dict: [String: Any] = [
        kAudioAggregateDeviceNameKey: "DualAudio Capture",
        kAudioAggregateDeviceUIDKey: "com.dualaudio.capture.\(UUID().uuidString)",
        kAudioAggregateDeviceIsPrivateKey: true,
        kAudioAggregateDeviceMainSubDeviceKey: speakersUID,
        kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: speakersUID]],
        kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: desc.uuid.uuidString,
                                           kAudioSubTapDriftCompensationKey: true]],
    ]
    var aggID = AudioObjectID(kAudioObjectUnknown)
    guard AudioHardwareCreateAggregateDevice(dict as CFDictionary, &aggID) == noErr else {
        AudioHardwareDestroyProcessTap(tapID)
        return nil
    }
    logLine("system tap ready: \(excluded.count) process objects excluded")
    return SystemTap(tapID: tapID, aggregateID: aggID, description: desc, excluded: Set(excluded), speakersUID: speakersUID)
}

/// A new capture tap and aggregate device in place of `old`. Screen Sharing's mute tap moves over
/// unchanged: rebuilding them too would leave the Mac mini's sound audible on this Mac (an echo) until the next
/// refresh. The old tap is destroyed only when the new one exists, so the apps stay muted while it is made; the caller
/// stops reading the old one first and starts reading the new one at once.
func replaceMainTap(_ old: SystemTap) -> SystemTap? {
    guard let new = createSystemTap(speakersUID: old.speakersUID) else { return nil }
    new.muteTapID = old.muteTapID
    new.muteAggregateID = old.muteAggregateID
    new.muteDescription = old.muteDescription
    new.muted = old.muted
    return new
}

/// Destroys only the capture tap and its aggregate device (see replaceMainTap)
func destroyMainTap(_ t: SystemTap) {
    AudioHardwareDestroyAggregateDevice(t.aggregateID)
    AudioHardwareDestroyProcessTap(t.tapID)
}

func destroySystemTap(_ t: SystemTap) {
    AudioHardwareDestroyAggregateDevice(t.aggregateID)
    AudioHardwareDestroyProcessTap(t.tapID)
    destroyMuteTap(t)
}
