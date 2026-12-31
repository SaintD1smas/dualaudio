import AudioToolbox
import CoreAudio
import Darwin
import Foundation

// DualAudioReceiver (Mac mini): plays UDP audio from DualAudioSender through a jitter buffer.
// Packet: "DAU2" | seq u32 BE | first frame index u64 BE | Int16 LE stereo frames (max 256)
// A packet with the header only (16 bytes) means: drop what is queued (the sender stopped muting the apps)
// usage: DualAudioReceiver <udpPort> <targetMs>
//
// Screen Sharing mutes the default output device while a viewer has audio. So the speakers are
// not the default: a public aggregate over the speakers, "DualAudio Out", is made default, and playback opens the
// speakers by device ID. The choice stays the user's: DualAudio plays only while "DualAudio Out" is the output
// chosen in this Mac's sound menu, and whatever else is chosen there stays chosen.

let args = CommandLine.arguments
let listenPort: UInt16 = args.count > 1 ? (UInt16(args[1]) ?? 5004) : 5004
let targetMs = args.count > 2 ? (Int(args[2]) ?? 120) : 120
let jb = JitterBuffer(targetFrames: targetMs * 48)
let aggUID = "com.dualaudio.out"

/// The time as HH:MM:SS, for the log: without it a log of hours cannot be read afterwards
func stamp() -> String {
    var seconds = time(nil)
    var parts = tm()
    localtime_r(&seconds, &parts)
    return String(format: "%02d:%02d:%02d", parts.tm_hour, parts.tm_min, parts.tm_sec)
}

// MARK: CoreAudio helpers

func allDevices() -> [AudioDeviceID] {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size)
    var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
    AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids)
    return ids
}

func stringProperty(_ id: AudioDeviceID, _ sel: AudioObjectPropertySelector) -> String {
    var addr = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var s: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &s) == noErr, let v = s else { return "" }
    return v.takeRetainedValue() as String
}

func hasOutput(_ id: AudioDeviceID) -> Bool {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams, mScope: kAudioObjectPropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size)
    return size > 0
}

func defaultOutput() -> AudioDeviceID {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var id = AudioDeviceID(0)
    var size = UInt32(MemoryLayout<AudioDeviceID>.size)
    AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id)
    return id
}

func setDefaultOutput(_ id: AudioDeviceID) {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var v = id
    AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, UInt32(MemoryLayout<AudioDeviceID>.size), &v)
}

func deviceForUID(_ uid: String) -> AudioDeviceID {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslateUIDToDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var cfUID = uid as CFString
    var dev = AudioDeviceID(0)
    var size = UInt32(MemoryLayout<AudioDeviceID>.size)
    withUnsafeMutablePointer(to: &cfUID) { q in
        _ = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr,
                                       UInt32(MemoryLayout<CFString>.size), q, &size, &dev)
    }
    return dev
}

func readMute(_ id: AudioDeviceID) -> UInt32 {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyMute, mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
    guard AudioObjectHasProperty(id, &addr) else { return 9 }
    var m: UInt32 = 0
    var size = UInt32(MemoryLayout<UInt32>.size)
    AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &m)
    return m
}

func volumeScalar(_ id: AudioDeviceID) -> Float32 {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyVolumeScalar, mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
    guard AudioObjectHasProperty(id, &addr) else { return 1 }
    var v: Float32 = 1
    var size = UInt32(MemoryLayout<Float32>.size)
    AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &v)
    return v
}

func setVolumeScalar(_ id: AudioDeviceID, _ v: Float32) {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyVolumeScalar, mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
    guard AudioObjectHasProperty(id, &addr) else { return }
    var value = v
    AudioObjectSetPropertyData(id, &addr, 0, nil, UInt32(MemoryLayout<Float32>.size), &value)
}

func clearMute(_ id: AudioDeviceID) {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyMute, mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
    guard AudioObjectHasProperty(id, &addr) else { return }
    var m: UInt32 = 0
    AudioObjectSetPropertyData(id, &addr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &m)
}

// MARK: Calls on this Mac

// An app with its microphone and its output both running is in a call (CallDetector.swift): DualAudio leaves this Mac
// alone until it ends, as it does for a call on the main Mac. Screen Sharing is no call, whatever it has running.
var calls = CallDetector()
var callers = Set<AudioObjectID>()
var inCall = false                      // written on the queue below, read under routeLock

func processObjects() -> [AudioObjectID] {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size)
    var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
    AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids)
    return ids
}

func isRunning(_ process: AudioObjectID, _ selector: AudioObjectPropertySelector) -> Bool {
    var addr = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var running: UInt32 = 0
    var size = UInt32(MemoryLayout<UInt32>.size)
    return AudioObjectGetPropertyData(process, &addr, 0, nil, &size, &running) == noErr && running != 0
}

func pollCall() {
    let current = processObjects()
    callers.formIntersection(current)
    var sees = false, micOpen = false
    for o in current where isRunning(o, kAudioProcessPropertyIsRunningInput) {
        if callers.contains(o) { micOpen = true }
        let bundle = stringProperty(o, kAudioProcessPropertyBundleID).lowercased()
        if isRunning(o, kAudioProcessPropertyIsRunningOutput) && !isNotACallApp(bundle: bundle)
            && !bundle.contains("screensharing") {
            sees = true
            callers.insert(o)
        }
    }
    let stillPlaying = callers.contains { isRunning($0, kAudioProcessPropertyIsRunningOutput) }
    if calls.update(sees: sees, micStillOpen: micOpen, stillPlaying: stillPlaying, now: Date().timeIntervalSinceReferenceDate) {
        routeLock.lock()
        inCall = calls.active
        routeLock.unlock()
    }
}

// MARK: Output routing

// The built-in speakers by their fixed UID; the name "Speakers" alone would also match a display's or a dock's
let outputs = allDevices().filter { hasOutput($0) }
guard let speakers = outputs.first(where: { stringProperty($0, kAudioDevicePropertyDeviceUID) == "BuiltInSpeakerDevice" })
        ?? outputs.first(where: { stringProperty($0, kAudioObjectPropertyName).contains("Speakers") }) else {
    fputs("Mac mini Speakers not found\n", stderr)
    exit(1)
}
let speakersUID = stringProperty(speakers, kAudioDevicePropertyDeviceUID)
let aggDesc: [String: Any] = [
    kAudioAggregateDeviceNameKey: "DualAudio Out",
    kAudioAggregateDeviceUIDKey: aggUID,
    kAudioAggregateDeviceIsPrivateKey: 0,
    kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: speakersUID]],
    kAudioAggregateDeviceMasterSubDeviceKey: speakersUID,
]

// The button in this Mac's menu bar (speaker-menu.swift) creates `off` to get the Mac's sound back, and removes it
// to hand it to DualAudio again. It outlives restarts of the receiver.
let folder = NSHomeDirectory() + "/.dualaudio-mini"
let offFlag = folder + "/off"
let volumeFile = folder + "/volume"     // the speakers' own volume while they are held at 1.0: outlives a killed receiver
let takeFlag = folder + "/take"         // "play here" from the button: choose DualAudio Out, whatever is chosen now

// DualAudio is silent while another output is chosen on this Mac, and while the main Mac has not been heard. The markers `aside` and `alone` tell the menu bar button and the MacBook's panel.
var aside = false
var alone = false
var lastHeard = Date()                  // the main Mac's last packet: sound, or its once-a-second "DAUH"
var lastSound = Date.distantPast        // its last packet with anything but silence in it
var sounding = false                    // marked in `sound`, so the button says "playing" only when it is true
var markedCall = false                  // marked in `call`
var speakersSince: Date?                // since when the speakers have been the output without being asked for
let silenceAllowed = 30.0
for name in ["aside", "alone", "take", "sound", "call"] { try? FileManager.default.removeItem(atPath: folder + "/" + name) }   // of a killed receiver

func mark(_ name: String, _ present: Bool, _ says: String) {
    if present {
        try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: folder + "/" + name, contents: nil)
    } else {
        try? FileManager.default.removeItem(atPath: folder + "/" + name)
    }
    print("\(stamp()) \(says)")
    fflush(stdout)
}

var aggregate = AudioDeviceID(0)        // "DualAudio Out": it exists while this Mac is offered to DualAudio
var playing = false                     // it is the output chosen here, so the main Mac's sound plays
var chosenOther = AudioDeviceID(0)      // the output chosen here instead of it; 0: none
var restoreSpeakersVolume: Float32 = 1
let routeLock = NSLock()                // the signal handler runs on another thread

/// Puts "DualAudio Out" into the sound menu, and chooses it if the speakers are chosen and nothing else was asked
/// for. Returns whether it chose it.
func offer() -> Bool {
    let stale = deviceForUID(aggUID)          // left over from a receiver that was killed
    let current = defaultOutput()
    let choose = chosenOther == 0 && (current == speakers || (stale != 0 && current == stale))
    if stale != 0 { AudioHardwareDestroyAggregateDevice(stale) }
    aggregate = 0
    let status = AudioHardwareCreateAggregateDevice(aggDesc as CFDictionary, &aggregate)
    if status != 0 || aggregate == 0 {
        fputs("Could not create aggregate (status \(status))\n", stderr)
        aggregate = 0
        return false
    }
    if choose { setDefaultOutput(aggregate) }
    return choose
}

/// The speakers back at the volume they had before DualAudio played on them
func releaseSpeakers() {
    setVolumeScalar(speakers, restoreSpeakersVolume)
    try? FileManager.default.removeItem(atPath: volumeFile)
    playing = false
}

/// Takes "DualAudio Out" out of the sound menu
func withdraw() {
    if playing { releaseSpeakers() }
    if aggregate == 0 { return }
    if defaultOutput() == aggregate { setDefaultOutput(speakers) }      // a device chosen on this Mac stays chosen
    AudioHardwareDestroyAggregateDevice(aggregate)
    aggregate = 0
}

func restoreAndExit() -> Never {
    routeLock.lock()
    withdraw()
    exit(0)
}
// Signals are handled on a queue: a signal handler proper may not call into CoreAudio. The main thread is
// busy receiving, so the queue is a global one.
signal(SIGHUP, SIG_IGN)
signal(SIGTERM, SIG_IGN)
signal(SIGINT, SIG_IGN)
let signalSources: [DispatchSourceSignal] = [SIGTERM, SIGINT].map { sig in
    let source = DispatchSource.makeSignalSource(signal: sig, queue: .global(qos: .userInitiated))
    source.setEventHandler {
        print("\(stamp()) stopped by signal \(sig)")
        fflush(stdout)
        restoreAndExit()
    }
    source.resume()
    return source
}

// Output unit bound to the speakers by ID (not the default device)
var halDesc = AudioComponentDescription(
    componentType: kAudioUnitType_Output,
    componentSubType: kAudioUnitSubType_HALOutput,
    componentManufacturer: kAudioUnitManufacturer_Apple,
    componentFlags: 0,
    componentFlagsMask: 0
)
guard let comp = AudioComponentFindNext(nil, &halDesc) else {
    fputs("HAL output component not found\n", stderr)
    restoreAndExit()
}
var unitOpt: AudioComponentInstance?
AudioComponentInstanceNew(comp, &unitOpt)
guard let unit = unitOpt else {
    fputs("Could not create output unit\n", stderr)
    restoreAndExit()
}
var device = speakers
AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &device,
                     UInt32(MemoryLayout<AudioDeviceID>.size))
var fmt = AudioStreamBasicDescription(
    mSampleRate: 48_000,
    mFormatID: kAudioFormatLinearPCM,
    mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
    mBytesPerPacket: 8,
    mFramesPerPacket: 1,
    mBytesPerFrame: 8,
    mChannelsPerFrame: 2,
    mBitsPerChannel: 32,
    mReserved: 0
)
AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &fmt,
                     UInt32(MemoryLayout<AudioStreamBasicDescription>.size))
var renderCB = AURenderCallbackStruct(
    inputProc: { _, _, _, _, frames, ioData -> OSStatus in
        guard let ioData = ioData else { return noErr }
        let abl = UnsafeMutableAudioBufferListPointer(ioData)
        if let buf = abl.first, let p = buf.mData?.assumingMemoryBound(to: Float.self) {
            jb.read(into: p, frames: Int(frames))
        }
        return noErr
    },
    inputProcRefCon: nil
)
AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &renderCB,
                     UInt32(MemoryLayout<AURenderCallbackStruct>.size))
AudioUnitInitialize(unit)

func play() {
    // Hardware volume stays at 1.0; the sender does every level change digitally, so the mini and the MacBook
    // stay level with each other at any volume. (The old 0.85 cost about 9.5 dB on the speakers' 4 dB-per-step scale.)
    // Still at 1.0 with a saved value: an earlier receiver was killed while it held the speakers
    let volume = volumeScalar(speakers)
    let saved = (try? String(contentsOfFile: volumeFile, encoding: .utf8)).flatMap { Float32($0) }
    restoreSpeakersVolume = volume > 0.99 ? saved ?? volume : volume
    try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
    try? "\(restoreSpeakersVolume)".write(toFile: volumeFile, atomically: true, encoding: .utf8)
    clearMute(speakers)
    setVolumeScalar(speakers, 1.0)
    AudioOutputUnitStart(unit)
    playing = true
    print("\(stamp()) playing, the output is DualAudio Out")
    fflush(stdout)
}

func stopPlaying() {
    AudioOutputUnitStop(unit)
    jb.flush()                  // what is queued must not play when DualAudio Out is chosen again
    releaseSpeakers()
}

/// Follows the menu bar button, the main Mac and the output chosen in this Mac's sound menu
func followSwitch() {
    routeLock.lock()
    defer { routeLock.unlock() }
    let off = FileManager.default.fileExists(atPath: offFlag)
    let asked = FileManager.default.fileExists(atPath: takeFlag)
    if asked { try? FileManager.default.removeItem(atPath: takeFlag) }
    if (Date().timeIntervalSince(lastHeard) > silenceAllowed) != alone {
        alone.toggle()
        mark("alone", alone, alone ? "no word from the main Mac, standing aside" : "the main Mac is back")
    }
    if inCall != markedCall {
        markedCall = inCall
        mark("call", inCall, inCall ? "a call on this Mac, DualAudio stands aside" : "the call ended")
    }
    if off || alone || inCall {
        if playing { stopPlaying() }
        if aggregate != 0 {
            withdraw()
            if off {
                print("\(stamp()) switched off on this Mac")
                fflush(stdout)
            }
        }
        if off { chosenOther = 0 }          // "switch on here" asks for DualAudio again
    } else {
        var chosenNow = false
        if aggregate == 0 || deviceForUID(aggUID) != aggregate {
            chosenNow = offer()
            if aggregate == 0 { return }
        }
        var current = chosenNow ? aggregate : defaultOutput()
        // The headphones chosen here are gone and macOS fell back to the speakers: DualAudio Out again
        let gone = current == speakers && chosenOther != 0 && chosenOther != speakers && !allDevices().contains(chosenOther)
        if current != aggregate && (asked || gone) {
            setDefaultOutput(aggregate)
            current = aggregate
        }
        if current == aggregate {
            chosenOther = 0
            speakersSince = nil
            if !playing { play() }
        } else if current != 0 {
            // The speakers count as a choice only once they have held: macOS falls back to them a moment before it
            // drops headphones from its list, and a just-chosen DualAudio Out can take a moment to stick
            if current != speakers {
                chosenOther = current
                speakersSince = nil
            } else if let since = speakersSince {
                if Date().timeIntervalSince(since) >= 2 { chosenOther = current }
            } else {
                speakersSince = Date()
            }
            if playing { stopPlaying() }
        }
    }
    let heardSound = playing && Date().timeIntervalSince(lastSound) < 3
    if heardSound != sounding {                 // not logged: it changes with every pause
        sounding = heardSound
        if sounding { FileManager.default.createFile(atPath: folder + "/sound", contents: nil) }
        else { try? FileManager.default.removeItem(atPath: folder + "/sound") }
    }
    let silentByChoice = !off && !alone && !inCall && !playing
    if silentByChoice != aside {
        aside = silentByChoice
        mark("aside", aside, aside ? "another output is chosen on this Mac, DualAudio is silent" : "the silence by choice ended")
    }
}

// MARK: UDP

let sock = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
if sock < 0 {
    perror("socket")
    restoreAndExit()
}
var rcvBuf: Int32 = 1 << 20
setsockopt(sock, SOL_SOCKET, SO_RCVBUF, &rcvBuf, socklen_t(MemoryLayout<Int32>.size))
// Wake up once a second even when nothing arrives, so the output keeps being checked and logged
// after the sender has stopped
var idle = timeval(tv_sec: 1, tv_usec: 0)
setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &idle, socklen_t(MemoryLayout<timeval>.size))
var addr = sockaddr_in()
addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
addr.sin_family = sa_family_t(AF_INET)
addr.sin_port = listenPort.bigEndian
addr.sin_addr.s_addr = INADDR_ANY
let bound = withUnsafePointer(to: &addr) {
    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        bind(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
    }
}
if bound < 0 {
    perror("bind")
    restoreAndExit()
}

print("DualAudioReceiver: UDP \(listenPort), target \(targetMs) ms, speakers id \(speakers)")
fflush(stdout)
followSwitch()
if aggregate == 0 && !FileManager.default.fileExists(atPath: offFlag) { exit(1) }      // no output to play on
let callTimer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "dualaudio.calls", qos: .utility))
callTimer.schedule(deadline: .now() + 1, repeating: 1)
callTimer.setEventHandler(handler: pollCall)
callTimer.resume()

var pkt = [UInt8](repeating: 0, count: 16 + 256 * 4)
var pcm = [Float](repeating: 0, count: 256 * 2)
var packets = 0
var lastReport = Date()
var lastMuteCheck = Date()

while true {
    var from = sockaddr_in()
    var fromSize = socklen_t(MemoryLayout<sockaddr_in>.size)
    let n = withUnsafeMutablePointer(to: &from) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(sock, &pkt, pkt.count, 0, $0, &fromSize) }
    }
    if n >= 4 && pkt[0] == 0x44 && pkt[1] == 0x41 && pkt[2] == 0x55 && (pkt[3] == 0x32 || pkt[3] == 0x48) {
        lastHeard = Date()
    }
    // Each hello is answered with whether this Mac takes part: if not, the main Mac plays for itself
    if n == 4 && pkt[0] == 0x44 && pkt[1] == 0x41 && pkt[2] == 0x55 && pkt[3] == 0x48 {
        var answer: [UInt8] = [0x44, 0x41, 0x55, 0x52, playing ? 1 : 0]         // "DAUR"
        _ = withUnsafeMutablePointer(to: &from) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(sock, &answer, 5, 0, $0, fromSize) }
        }
    }
    if n >= 16 && pkt[0] == 0x44 && pkt[1] == 0x41 && pkt[2] == 0x55 && pkt[3] == 0x32 {
        var start: UInt64 = 0
        for k in 0..<8 {
            start = (start << 8) | UInt64(pkt[8 + k])
        }
        let frames = (n - 16) / 4
        if n == 16 {
            jb.flush()          // header only: the sender stopped muting the apps, so what is queued must not play now
        } else if playing && frames > 0 && frames <= 256 && start < 1 << 62 {       // a larger index is no packet of ours and would overflow
            var loud = false            // the sender's dither alone is a step or two either way
            for i in 0..<(frames * 2) {
                let v = Int16(bitPattern: UInt16(pkt[16 + i * 2]) | (UInt16(pkt[16 + i * 2 + 1]) << 8))
                if v > 16 || v < -16 { loud = true }
                pcm[i] = Float(v) / 32768.0
            }
            if loud { lastSound = Date() }
            pcm.withUnsafeBufferPointer { jb.write(start: Int64(start), frames: frames, $0.baseAddress!) }
            packets += 1
        }
    }
    if Date().timeIntervalSince(lastMuteCheck) >= 0.2 {      // so a choice in the sound menu takes effect at once
        followSwitch()
        routeLock.lock()
        // Read before clearing, so a re-applied mute shows up in the log
        if playing && readMute(speakers) != 0 {
            print("\(stamp()) speakers were muted, clearing")
            clearMute(speakers)
        }
        routeLock.unlock()
        lastMuteCheck = Date()
    }
    if Date().timeIntervalSince(lastReport) >= 5 {
        let s = jb.stats()
        print(String(format: "packets=%d underruns=%d overruns=%d skips=%d late=%d fill=%.1f ms speakers_mute=%u at=%@",
                     packets, s.underruns, s.overruns, s.skips, s.late, s.fillMs, readMute(speakers), stamp()))
        fflush(stdout)
        lastReport = Date()
    }
}
