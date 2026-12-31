import AudioToolbox
import CoreAudio
import Foundation

// DualAudioCalibrate <control dir>: measures the two Macs with the MacBook's own microphone.
// It asks the running sender to play its calibration sequence (the `test` file, see TestSignal), records the
// microphone for the whole sequence and analyses it (Calibration.swift): how far the Mac mini is behind or ahead of
// the MacBook, how loud each is, and whether the Mac mini's sound comes back as an echo.
// Prints key=value lines; exit status 0 on a usable measurement, 2 if the analysis refused it, 1 on a setup error.
// Needs the Microphone permission of whoever runs it (the Terminal, or DualAudio.app when started from the menu).

let secondsToRecord = 17
let sampleRate = 48_000

func deviceUID(_ id: AudioDeviceID) -> String {
    var a = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceUID, mScope: kAudioObjectPropertyScopeGlobal,
                                       mElement: kAudioObjectPropertyElementMain)
    var s: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, &s) == noErr, let v = s else { return "" }
    return v.takeRetainedValue() as String
}

/// The MacBook's own microphone: it is where you sit, and it is the clock the whole recording shares.
func builtInMicrophone() -> AudioDeviceID? {
    var a = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal,
                                       mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size)
    var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
    AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size, &ids)
    if let mic = ids.first(where: { deviceUID($0) == "BuiltInMicrophoneDevice" }) { return mic }
    var dflt = AudioDeviceID(0)
    var dsize = UInt32(MemoryLayout<AudioDeviceID>.size)
    var da = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                                        mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &da, 0, nil, &dsize, &dflt)
    return dflt == 0 ? nil : dflt
}

final class MicRecorder {
    var samples = [Float](repeating: 0, count: secondsToRecord * sampleRate)
    var count = 0
    var renderErrors = 0
    let unit: AudioComponentInstance
    let channels: Int
    var buffer: UnsafeMutablePointer<Float>

    init?(device: AudioDeviceID) {
        var desc = AudioComponentDescription(componentType: kAudioUnitType_Output, componentSubType: kAudioUnitSubType_HALOutput,
                                             componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        guard let comp = AudioComponentFindNext(nil, &desc) else { return nil }
        var u: AudioComponentInstance?
        AudioComponentInstanceNew(comp, &u)
        guard let unit = u else { return nil }
        self.unit = unit

        var one: UInt32 = 1, zero: UInt32 = 0
        AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &one, 4)
        AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &zero, 4)
        var dev = device
        AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &dev,
                             UInt32(MemoryLayout<AudioDeviceID>.size))

        var inFormat = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 1, &inFormat, &size)
        guard Int(inFormat.mSampleRate) == sampleRate, inFormat.mChannelsPerFrame > 0 else {
            fputs("The microphone runs at \(inFormat.mSampleRate) Hz; 48000 is needed\n", stderr)
            return nil
        }
        channels = Int(inFormat.mChannelsPerFrame)
        var out = AudioStreamBasicDescription(
            mSampleRate: Float64(sampleRate), mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: UInt32(4 * channels), mFramesPerPacket: 1, mBytesPerFrame: UInt32(4 * channels),
            mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 32, mReserved: 0)
        AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, &out,
                             UInt32(MemoryLayout<AudioStreamBasicDescription>.size))
        buffer = .allocate(capacity: 4096 * channels)

        var callback = AURenderCallbackStruct(
            inputProc: { refCon, flags, timestamp, bus, frames, _ -> OSStatus in
                let r = Unmanaged<MicRecorder>.fromOpaque(refCon).takeUnretainedValue()
                let n = Int(frames)
                guard n > 0, n <= 4096 else { return noErr }
                var list = AudioBufferList(mNumberBuffers: 1,
                                           mBuffers: AudioBuffer(mNumberChannels: UInt32(r.channels),
                                                                 mDataByteSize: UInt32(n * r.channels * 4),
                                                                 mData: UnsafeMutableRawPointer(r.buffer)))
                let status = AudioUnitRender(r.unit, flags, timestamp, bus, frames, &list)
                if status != noErr { r.renderErrors += 1; return status }
                let take = min(n, r.samples.count - r.count)
                for i in 0..<take { r.samples[r.count + i] = r.buffer[i * r.channels] }
                r.count += take
                return noErr
            },
            inputProcRefCon: Unmanaged.passUnretained(self).toOpaque())
        AudioUnitSetProperty(unit, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0, &callback,
                             UInt32(MemoryLayout<AURenderCallbackStruct>.size))
        guard AudioUnitInitialize(unit) == noErr else { return nil }
    }

    func start() { AudioOutputUnitStart(unit) }
    func stop() { AudioOutputUnitStop(unit) }
}

let dir = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : NSHomeDirectory() + "/.dualaudio"
let testFile = dir + "/test"

guard let mic = builtInMicrophone(), let recorder = MicRecorder(device: mic) else {
    print("ok=0\ncode=noMic\nreason=Could not open the MacBook's microphone")
    exit(1)
}
recorder.start()
Thread.sleep(forTimeInterval: 0.6)                         // the sequence starts in the sender after this
try? "cal".write(toFile: testFile, atomically: true, encoding: .utf8)
while recorder.count < recorder.samples.count { Thread.sleep(forTimeInterval: 0.1) }
try? FileManager.default.removeItem(atPath: testFile)
recorder.stop()

if recorder.renderErrors > 5 {
    print("ok=0\ncode=micSilent\nreason=The microphone gives no sound: allow DualAudio or Terminal to use it in System Settings")
    exit(1)
}
let peak = recorder.samples.map { abs($0) }.max() ?? 0
print(String(format: "recorded=%.1f s, mic peak=%.4f", Double(recorder.count) / Double(sampleRate), peak))

// Keep the recording (raw Float32, 48 kHz, mono) and show its loudness over time, so a failed measurement can be read
recorder.samples.withUnsafeBufferPointer { buffer in
    try? Data(buffer: buffer).write(to: URL(fileURLWithPath: dir + "/calibration.f32"))
}
var profile: [String] = []
for half in 0..<(recorder.samples.count / (sampleRate / 2)) {
    var sum = 0.0
    for i in (half * sampleRate / 2)..<((half + 1) * sampleRate / 2) { sum += Double(recorder.samples[i] * recorder.samples[i]) }
    profile.append(String(format: "%.0f", 10 * log10(max(sum / Double(sampleRate / 2), 1e-12))))
}
print("loudness per half second (dBFS): " + profile.joined(separator: " "))

switch analyzeCalibration(recorder.samples) {
case .success(let r):
    print("ok=1")
    print(String(format: "delay_offset_ms=%.2f", r.delayOffsetMs))
    print(String(format: "level_diff_db=%.2f", r.levelDifference))
    print(String(format: "local_level=%.1f\nmini_level=%.1f\nroom_level=%.1f", r.localLevel, r.miniLevel, r.floorLevel))
    print(String(format: "chirp_quality=%.1f\nchirp_spread_ms=%.2f", r.chirpQuality, r.chirpSpreadMs))
    print(String(format: "macbook_tail_db=%.1f\nmini_tail_db=%.1f", r.localTail, r.miniTail))
case .failure(let why):
    print("ok=0\ncode=\(why)\nreason=\(why.rawValue)")
    exit(2)
}
