import AudioToolbox
import CoreAudio
import Foundation

// Read-only: which processes the system says are running audio input or output right now, and whether any input
// device is in use. This is what meeting detectors (Granola, break reminders and the like) look at, so it shows what
// DualAudio looks like from outside.
// build+run: swiftc -O tools/processes.swift -o "$TMPDIR/processes" && "$TMPDIR/processes" [seconds]
// With a number of seconds it prints again whenever something changes, for that long.

func get<T>(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector, _ zero: T,
            scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> T? {
    var a = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    guard AudioObjectHasProperty(id, &a) else { return nil }
    var v = zero
    var size = UInt32(MemoryLayout<T>.size)
    return AudioObjectGetPropertyData(id, &a, 0, nil, &size, &v) == noErr ? v : nil
}

func list<T>(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector, _ zero: T) -> [T] {
    var a = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                       mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(id, &a, 0, nil, &size) == noErr, size > 0 else { return [] }
    var out = [T](repeating: zero, count: Int(size) / MemoryLayout<T>.size)
    AudioObjectGetPropertyData(id, &a, 0, nil, &size, &out)
    return out
}

func name(_ id: AudioObjectID) -> String {
    var a = AudioObjectPropertyAddress(mSelector: kAudioObjectPropertyName, mScope: kAudioObjectPropertyScopeGlobal,
                                       mElement: kAudioObjectPropertyElementMain)
    var s: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, &s) == noErr, let v = s else { return "" }
    return v.takeRetainedValue() as String
}

func bundle(_ id: AudioObjectID) -> String {
    var a = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyBundleID, mScope: kAudioObjectPropertyScopeGlobal,
                                       mElement: kAudioObjectPropertyElementMain)
    var s: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, &s) == noErr, let v = s else { return "" }
    return v.takeRetainedValue() as String
}

func report() -> String {
    var lines: [String] = []
    let system = AudioObjectID(kAudioObjectSystemObject)
    for (label, selector) in [("default output", kAudioHardwarePropertyDefaultOutputDevice),
                              ("default input", kAudioHardwarePropertyDefaultInputDevice),
                              ("default system output", kAudioHardwarePropertyDefaultSystemOutputDevice)] {
        let d: AudioDeviceID = get(system, selector, 0) ?? 0
        lines.append("\(label): \(name(d)) [id \(d)]")
    }
    lines.append("processes with audio input or output running:")
    for p in list(system, kAudioHardwarePropertyProcessObjectList, AudioObjectID(0)) {
        let input: UInt32 = get(p, kAudioProcessPropertyIsRunningInput, 0) ?? 0
        let output: UInt32 = get(p, kAudioProcessPropertyIsRunningOutput, 0) ?? 0
        guard input != 0 || output != 0 else { continue }
        let pid: pid_t = get(p, kAudioProcessPropertyPID, 0) ?? 0
        lines.append("  pid \(pid) \(bundle(p))  input=\(input) output=\(output)")
        // The devices this process is using, per direction: a detector maps "process has input running" to these
        for (label, scope) in [("input", kAudioObjectPropertyScopeInput), ("output", kAudioObjectPropertyScopeOutput)] {
            var a = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyDevices, mScope: scope,
                                               mElement: kAudioObjectPropertyElementMain)
            var size: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(p, &a, 0, nil, &size) == noErr, size > 0 else { continue }
            var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
            AudioObjectGetPropertyData(p, &a, 0, nil, &size, &ids)
            let transports = ids.map { id -> String in
                let t: UInt32 = get(id, kAudioDevicePropertyTransportType, 0) ?? 0
                let b = [UInt8((t >> 24) & 255), UInt8((t >> 16) & 255), UInt8((t >> 8) & 255), UInt8(t & 255)]
                return "\(name(id).isEmpty ? "(hidden)" : name(id)) [id \(id), \(String(bytes: b, encoding: .ascii) ?? "?")]"
            }
            lines.append("      \(label) devices: \(transports.joined(separator: ", "))")
        }
    }
    lines.append("input devices in use somewhere:")
    for d in list(system, kAudioHardwarePropertyDevices, AudioDeviceID(0)) {
        let hasInput = !list(d, kAudioDevicePropertyStreams, AudioStreamID(0)).isEmpty
        var a = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams, mScope: kAudioObjectPropertyScopeInput,
                                           mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        AudioObjectGetPropertyDataSize(d, &a, 0, nil, &size)
        guard size > 0 || hasInput else { continue }
        let running: UInt32 = get(d, kAudioDevicePropertyDeviceIsRunningSomewhere, 0) ?? 0
        if size > 0 { lines.append("  \(name(d)) [id \(d)]  running=\(running)") }
    }
    return lines.joined(separator: "\n")
}

let seconds = CommandLine.arguments.count > 1 ? Double(CommandLine.arguments[1]) ?? 0 : 0
var last = report()
print(last)
let end = Date().addingTimeInterval(seconds)
while Date() < end {
    Thread.sleep(forTimeInterval: 0.5)
    let now = report()
    if now != last {
        print("\n-- changed at \(Date()):\n\(now)")
        fflush(stdout)
        last = now
    }
}
