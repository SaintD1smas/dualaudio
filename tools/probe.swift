import AudioToolbox
import CoreAudio
import Foundation

// Read-only report on every audio output device: volume curve, latency, rates, buffer sizes.
// Used to ground the per-device level logic in what each Mac's speakers really do.
// build+run: swiftc -O tools/probe.swift -o "$TMPDIR/probe" && "$TMPDIR/probe"

func addr(_ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
          _ element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: element)
}

func get<T>(_ id: AudioObjectID, _ a: AudioObjectPropertyAddress, _ zero: T) -> T? {
    var a = a
    guard AudioObjectHasProperty(id, &a) else { return nil }
    var v = zero
    var size = UInt32(MemoryLayout<T>.size)
    return AudioObjectGetPropertyData(id, &a, 0, nil, &size, &v) == noErr ? v : nil
}

func string(_ id: AudioObjectID, _ sel: AudioObjectPropertySelector) -> String {
    var a = addr(sel)
    var s: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, &s) == noErr, let v = s else { return "" }
    return v.takeRetainedValue() as String
}

func fourCC(_ v: UInt32) -> String {
    let b = [UInt8((v >> 24) & 255), UInt8((v >> 16) & 255), UInt8((v >> 8) & 255), UInt8(v & 255)]
    return String(bytes: b, encoding: .ascii) ?? "\(v)"
}

func list<T>(_ id: AudioObjectID, _ a: AudioObjectPropertyAddress, _ zero: T) -> [T] {
    var a = a
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(id, &a, 0, nil, &size) == noErr, size > 0 else { return [] }
    var out = [T](repeating: zero, count: Int(size) / MemoryLayout<T>.size)
    AudioObjectGetPropertyData(id, &a, 0, nil, &size, &out)
    return out
}

func dbForScalar(_ id: AudioObjectID, _ s: Float32) -> Float32? {
    var a = addr(kAudioDevicePropertyVolumeScalarToDecibels, kAudioDevicePropertyScopeOutput)
    guard AudioObjectHasProperty(id, &a) else { return nil }
    var v = s
    var size = UInt32(MemoryLayout<Float32>.size)
    return AudioObjectGetPropertyData(id, &a, 0, nil, &size, &v) == noErr ? v : nil
}

let host = ProcessInfo.processInfo.hostName
print("host: \(host)")
let defaultOut: AudioDeviceID = get(AudioObjectID(kAudioObjectSystemObject), addr(kAudioHardwarePropertyDefaultOutputDevice), 0) ?? 0

for id in list(AudioObjectID(kAudioObjectSystemObject), addr(kAudioHardwarePropertyDevices), AudioDeviceID(0)) {
    let streams = list(id, addr(kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput), AudioStreamID(0))
    if streams.isEmpty { continue }
    let transport: UInt32 = get(id, addr(kAudioDevicePropertyTransportType), 0) ?? 0
    print("\n== \(string(id, kAudioObjectPropertyName))  [id \(id), uid \(string(id, kAudioDevicePropertyDeviceUID)), transport \(fourCC(transport))]\(id == defaultOut ? "  <- default output" : "")")

    let rate: Float64 = get(id, addr(kAudioDevicePropertyNominalSampleRate), 0) ?? 0
    let frames: UInt32 = get(id, addr(kAudioDevicePropertyBufferFrameSize, kAudioObjectPropertyScopeGlobal), 0) ?? 0
    let range: AudioValueRange = get(id, addr(kAudioDevicePropertyBufferFrameSizeRange), AudioValueRange()) ?? AudioValueRange()
    let latency: UInt32 = get(id, addr(kAudioDevicePropertyLatency, kAudioDevicePropertyScopeOutput), 0) ?? 0
    let safety: UInt32 = get(id, addr(kAudioDevicePropertySafetyOffset, kAudioDevicePropertyScopeOutput), 0) ?? 0
    var streamLatency: UInt32 = 0
    for s in streams { streamLatency = max(streamLatency, get(s, addr(kAudioStreamPropertyLatency), 0) ?? 0) }
    let total = Double(latency + safety + streamLatency + frames)
    print(String(format: "rate %.0f Hz | buffer %u frames (range %.0f-%.0f) | device latency %u + safety %u + stream %u frames",
                 rate, frames, range.mMinimum, range.mMaximum, latency, safety, streamLatency))
    if rate > 0 { print(String(format: "estimated output latency incl. one buffer: %.1f ms", total / rate * 1000)) }

    let ch = get(id, addr(kAudioDevicePropertyVolumeScalar, kAudioDevicePropertyScopeOutput, 0), Float32(0))
    let c1 = get(id, addr(kAudioDevicePropertyVolumeScalar, kAudioDevicePropertyScopeOutput, 1), Float32(0))
    let main = get(id, addr(kAudioDevicePropertyVolumeScalar, kAudioDevicePropertyScopeOutput), Float32(0))
    print("volume scalar: main=\(main.map { String(format: "%.3f", $0) } ?? "-") ch0=\(ch.map { String(format: "%.3f", $0) } ?? "-") ch1=\(c1.map { String(format: "%.3f", $0) } ?? "-")")
    if dbForScalar(id, 1) != nil {
        let row = stride(from: 0.0, through: 1.0, by: 0.0625).map { s -> String in
            String(format: "%3.0f%%:%6.1f", s * 100, Double(dbForScalar(id, Float32(s)) ?? .nan))
        }
        print("native taper, scalar -> dB (16 steps):")
        for chunk in stride(from: 0, to: row.count, by: 6) { print("  " + row[chunk..<min(chunk + 6, row.count)].joined(separator: "  ")) }
    } else {
        print("native taper: no scalar->dB conversion exposed")
    }
    if let now: Float32 = get(id, addr(kAudioDevicePropertyVolumeDecibels, kAudioDevicePropertyScopeOutput), 0) {
        print(String(format: "current volume in dB as the device reports it: %.2f dB (scalar %.3f)", now, main ?? -1))
    }
    // The volume control objects carry the device's own scalar<->dB conversion
    for control in list(id, addr(kAudioObjectPropertyControlList), AudioObjectID(0)) {
        let cls: UInt32 = get(control, addr(kAudioObjectPropertyClass), 0) ?? 0
        guard cls == kAudioVolumeControlClassID else { continue }
        var rows: [String] = []
        for s in [Float32(0.1), 0.25, 0.5, 0.75, 0.9, 1.0] {
            var a = addr(kAudioLevelControlPropertyConvertScalarToDecibels)
            var size = UInt32(MemoryLayout<Float32>.size)
            var output = s
            if AudioObjectGetPropertyData(control, &a, 0, nil, &size, &output) == noErr {
                rows.append(String(format: "%.2f->%.1f dB", s, output))
            }
        }
        print("volume control \(control): " + (rows.isEmpty ? "no conversion" : rows.joined(separator: "  ")))
    }
    var dbRangeAddr = addr(kAudioDevicePropertyVolumeRangeDecibels, kAudioDevicePropertyScopeOutput)
    if AudioObjectHasProperty(id, &dbRangeAddr) {
        var r = AudioValueRange()
        var size = UInt32(MemoryLayout<AudioValueRange>.size)
        if AudioObjectGetPropertyData(id, &dbRangeAddr, 0, nil, &size, &r) == noErr {
            print(String(format: "volume range: %.1f dB ... %.1f dB", r.mMinimum, r.mMaximum))
        }
    }
    if let m: UInt32 = get(id, addr(kAudioDevicePropertyMute, kAudioDevicePropertyScopeOutput), 0) { print("mute: \(m)") }
}
