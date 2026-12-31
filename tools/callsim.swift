import AudioToolbox
import CoreAudio
import Foundation

// Looks like a call to the system, without a microphone: this process has audio input running (a tap read through a
// hidden aggregate device, as DualAudioSender does) and audio output running (silence to the speakers) at the same
// time. DualAudioSender should take it for a call and step aside; run it, then read ~/.dualaudio/sender.log.
// build+run: swiftc -O tools/callsim.swift -o "$TMPDIR/callsim" && "$TMPDIR/callsim" [seconds]
// Needs the System Audio Recording permission of the app that starts it, like the sender.

let seconds = CommandLine.arguments.count > 1 ? Double(CommandLine.arguments[1]) ?? 30 : 30

func property<T>(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector, _ zero: T) -> T? {
    var a = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                       mElement: kAudioObjectPropertyElementMain)
    var v = zero
    var size = UInt32(MemoryLayout<T>.size)
    return AudioObjectGetPropertyData(id, &a, 0, nil, &size, &v) == noErr ? v : nil
}

var speakers = AudioDeviceID(0)
var devices = [AudioDeviceID]()
do {
    var a = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal,
                                       mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size)
    devices = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
    AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size, &devices)
}
var speakersUID = ""
for d in devices {
    var a = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceUID, mScope: kAudioObjectPropertyScopeGlobal,
                                       mElement: kAudioObjectPropertyElementMain)
    var s: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    if AudioObjectGetPropertyData(d, &a, 0, nil, &size, &s) == noErr, let uid = s?.takeRetainedValue() as String?,
       uid == "BuiltInSpeakerDevice" {
        speakers = d
        speakersUID = uid
    }
}
guard speakers != 0 else { print("no built-in speakers"); exit(1) }

var component = AudioComponentDescription(componentType: kAudioUnitType_Output, componentSubType: kAudioUnitSubType_HALOutput,
                                          componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0,
                                          componentFlagsMask: 0)
let comp = AudioComponentFindNext(nil, &component)!

// Output: silence to the speakers
var out: AudioComponentInstance?
AudioComponentInstanceNew(comp, &out)
var sp = speakers
AudioUnitSetProperty(out!, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &sp, UInt32(MemoryLayout<AudioDeviceID>.size))
var render = AURenderCallbackStruct(inputProc: { _, _, _, _, _, ioData -> OSStatus in
    if let abl = ioData {
        for b in UnsafeMutableAudioBufferListPointer(abl) { memset(b.mData, 0, Int(b.mDataByteSize)) }
    }
    return noErr
}, inputProcRefCon: nil)
AudioUnitSetProperty(out!, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &render, UInt32(MemoryLayout<AURenderCallbackStruct>.size))
AudioUnitInitialize(out!)
AudioOutputUnitStart(out!)

// Input: a tap of nothing in particular (global, unmuted, this process left out), read through a hidden aggregate device
var myObject = AudioObjectID(kAudioObjectUnknown)
var pid = getpid()
var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
                                      mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
var size = UInt32(MemoryLayout<AudioObjectID>.size)
AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, UInt32(MemoryLayout<pid_t>.size), &pid, &size, &myObject)
let desc = CATapDescription(stereoGlobalTapButExcludeProcesses: [myObject])
desc.isPrivate = true
desc.muteBehavior = .unmuted
var tap = AudioObjectID(kAudioObjectUnknown)
guard AudioHardwareCreateProcessTap(desc, &tap) == noErr else { print("tap failed: System Audio Recording permission?"); exit(1) }
let dict: [String: Any] = [
    kAudioAggregateDeviceNameKey: "callsim",
    kAudioAggregateDeviceUIDKey: "com.dualaudio.callsim.\(UUID().uuidString)",
    kAudioAggregateDeviceIsPrivateKey: true,
    kAudioAggregateDeviceMainSubDeviceKey: speakersUID,
    kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: speakersUID]],
    kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: desc.uuid.uuidString, kAudioSubTapDriftCompensationKey: true]],
]
var aggregate = AudioObjectID(kAudioObjectUnknown)
guard AudioHardwareCreateAggregateDevice(dict as CFDictionary, &aggregate) == noErr else { print("aggregate failed"); exit(1) }
var proc: AudioDeviceIOProcID?
AudioDeviceCreateIOProcIDWithBlock(&proc, aggregate, nil) { _, _, _, _, _ in }
AudioDeviceStart(aggregate, proc)

print("callsim: input and output running for \(Int(seconds)) s (pid \(getpid()))")
fflush(stdout)
Thread.sleep(forTimeInterval: seconds)
AudioDeviceStop(aggregate, proc)
AudioDeviceDestroyIOProcID(aggregate, proc!)
AudioHardwareDestroyAggregateDevice(aggregate)
AudioHardwareDestroyProcessTap(tap)
AudioOutputUnitStop(out!)
print("callsim: done")
