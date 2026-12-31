import AudioToolbox
import CoreAudio
import Darwin
import Foundation

// DualAudioSender (MacBook): captures the Mac's system audio through a process tap (tap.swift), plays it on
// the MacBook speakers after a delay, and sends it as UDP packets to the Mac mini receiver.
// Routing (control file line route=native|blackhole, read at start):
//   native (default): nothing about the system's outputs is changed. The tap mutes the apps it captures, the MacBook's
//     volume keys work the speakers as always, and that volume is the master level for the Mac mini too.
//   blackhole: the older way. BlackHole 2ch becomes the silent default output and its volume (the keys) is the master.
// usage: DualAudioSender <miniIP> <udpPort> <controlFile>
// control file lines: mini_db=<dB>, local_db=<dB>, boost_db=<dB>, local_delay_ms=<ms>, autolevel=<0|1>, capture=<auto|always>,
// mini_ceiling_db=<dBFS>, local_ceiling_db=<dBFS>
// boost_db and the two trims can add gain; a look-ahead limiter (Limiter.swift) on each output keeps it from clipping.

let args = CommandLine.arguments
let miniIP = args.count > 1 ? args[1] : "127.0.0.1"       // dualaudio.sh always passes it
let miniPort = args.count > 2 ? (UInt16(args[2]) ?? 5004) : 5004
let controlPath = args.count > 3 ? args[3] : NSHomeDirectory() + "/.dualaudio/control"

// MARK: CoreAudio helpers

func allDevices() -> [AudioDeviceID] {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                          mScope: kAudioObjectPropertyScopeGlobal,
                                          mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size)
    var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
    AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids)
    return ids
}

func deviceName(_ id: AudioDeviceID) -> String {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioObjectPropertyName,
                                          mScope: kAudioObjectPropertyScopeGlobal,
                                          mElement: kAudioObjectPropertyElementMain)
    var name: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &name) == noErr, let v = name else {
        return ""
    }
    return v.takeRetainedValue() as String
}

func volumeScalar(_ id: AudioDeviceID) -> Float32 {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyVolumeScalar,
                                          mScope: kAudioDevicePropertyScopeOutput,
                                          mElement: kAudioObjectPropertyElementMain)
    var v: Float32 = 1
    var size = UInt32(MemoryLayout<Float32>.size)
    AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &v)
    return v
}

func masterGain(_ id: AudioDeviceID) -> Float32 {
    var muteAddr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyMute,
                                              mScope: kAudioDevicePropertyScopeOutput,
                                              mElement: kAudioObjectPropertyElementMain)
    var muted: UInt32 = 0
    var size = UInt32(MemoryLayout<UInt32>.size)
    if AudioObjectGetPropertyData(id, &muteAddr, 0, nil, &size, &muted) == noErr && muted != 0 {
        return 0
    }
    // BlackHole reports its volume in dB (-64...0, linear in dB like the built-in speakers)
    var dbAddr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyVolumeDecibels,
                                            mScope: kAudioDevicePropertyScopeOutput,
                                            mElement: kAudioObjectPropertyElementMain)
    var db: Float32 = 0
    size = UInt32(MemoryLayout<Float32>.size)
    if AudioObjectGetPropertyData(id, &dbAddr, 0, nil, &size, &db) != noErr {
        db = masterDbFromScalar(volumeScalar(id))
    }
    return gainForMasterDb(db, muted: false)
}

func setVolumeScalar(_ id: AudioDeviceID, _ v: Float32) {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyVolumeScalar,
                                          mScope: kAudioDevicePropertyScopeOutput,
                                          mElement: kAudioObjectPropertyElementMain)
    var value = max(0, min(1, v))
    AudioObjectSetPropertyData(id, &addr, 0, nil, UInt32(MemoryLayout<Float32>.size), &value)
}

func defaultOutputDevice() -> AudioDeviceID {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                          mScope: kAudioObjectPropertyScopeGlobal,
                                          mElement: kAudioObjectPropertyElementMain)
    var id = AudioDeviceID(0)
    var size = UInt32(MemoryLayout<AudioDeviceID>.size)
    AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id)
    return id
}

func setDefaultOutputDevice(_ id: AudioDeviceID) {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                          mScope: kAudioObjectPropertyScopeGlobal,
                                          mElement: kAudioObjectPropertyElementMain)
    var v = id
    AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil,
                               UInt32(MemoryLayout<AudioDeviceID>.size), &v)
}

func setMute(_ id: AudioDeviceID, _ muted: UInt32) {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyMute,
                                          mScope: kAudioDevicePropertyScopeOutput,
                                          mElement: kAudioObjectPropertyElementMain)
    var m = muted
    AudioObjectSetPropertyData(id, &addr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &m)
}

// MARK: Gains (written by the control-file timer, read by audio callbacks)

final class Gains {
    private var lock = os_unfair_lock_s()
    private var mini: Float = 1
    private var local: Float = 1
    private var boost: Float = 1      // common gain for both outputs
    private var master: Float = 1     // BlackHole's volume: the system volume keys control both outputs
    private var fixedMaster = false   // calibration plays at a fixed level, whatever the keys are set to
    private var localFollowsMaster = true   // false when the speakers' own volume already is the master

    func set(mini m: Float, local l: Float, boost b: Float) {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        mini = m
        local = l
        boost = b
    }

    func setLocalFollowsMaster(_ follows: Bool) {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        localFollowsMaster = follows
    }

    func setFixedMaster(_ fixed: Bool) {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        fixedMaster = fixed
    }

    func setMaster(_ m: Float) {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        master = m
    }

    func miniGain() -> Float {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return mini * boost * (fixedMaster ? 1 : master)
    }

    func localGain() -> Float {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return local * boost * (localFollowsMaster && !fixedMaster ? master : 1)
    }
}

// MARK: Sender

final class Sender {
    let inputUnit: AudioComponentInstance
    let outputUnit: AudioComponentInstance
    let speakersUID: String
    let local = JitterBuffer(targetFrames: 125 * 48)
    let gains = Gains()
    let sock: Int32
    var dest = sockaddr_in()
    var connected = false          // the socket is connected to the mini: sending skips the route lookup
    var sendFailures = 0           // packets the system refused to send, in a row; and why (watched by checkConnection)
    var sendError: Int32 = 0
    var linkDown = false
    var inputIndex: Int64 = 0      // absolute index of the next captured frame
    var nextSend: Int64 = 0        // absolute index of the first frame in the next packet
    var seq: UInt32 = 0
    var packetsSent = 0
    var inBuf = [Float](repeating: 0, count: 4096 * 2)
    var stage = [Float](repeating: 0, count: 4096 * 2)
    var stageFrames = 0
    var pkt = [UInt8](repeating: 0, count: 16 + 256 * 4)
    var currentLocalGain: Float = 0
    var currentMiniGain: Float = 0
    var inSumSq: Double = 0        // captured-level meter, reset by the stats timer
    var inSamples: Double = 0
    var inPeak: Float = 0
    var outPeak: Float = 0         // peak sent to the mini, reset by the control timer
    var localPeak: Float = 0       // peak played on the MacBook
    let leveler = Leveler()           // optional automatic loudness leveling (autolevel=1)
    let localLimiter = Limiter()
    var dither = Dither()
    // Test sounds (the `test` file): 0 off, 1 noise alternating between the Macs, 2 noise on both, 3 calibration sequence
    var testMode = 0
    var capturing = true           // the capture runs only while something plays (CaptureGate.swift)
    var gatePeak: Float = 0        // loudest sample since the gate last looked
    var framesCaptured: Int64 = 0  // frames the capture has delivered since the start: stops moving when it stalls
    var gatingEnabled = true
    var pauseForCalls = true       // step aside while a call is going on (CallDetector.swift)
    var miniWanted = true              // "play on the Mac mini" in the panel
    var test = TestSignal()
    let testLocal = UnsafeMutablePointer<Float>.allocate(capacity: 4096 * 2)
    let testMini = UnsafeMutablePointer<Float>.allocate(capacity: 4096 * 2)
    let miniLimiter = Limiter()
    // The built-in speakers are small: below these frequencies they only rattle (the mini's more so than the MacBook's)
    var localHighPass = HighPass(cutoff: 70)
    var miniHighPass = HighPass(cutoff: 150)
    var scratch = [Float](repeating: 0, count: 256 * 2)
    // The last three packets, so each one can be sent a second time two packets later (see sendPacket)
    let packetSize = 16 + 256 * 4
    var history = [UInt8](repeating: 0, count: 3 * (16 + 256 * 4))

    init(speakers: AudioDeviceID, ip: String, port: UInt16) {
        speakersUID = deviceUIDOf(speakers)
        sock = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        // DSCP EF (voice): Wi-Fi sends it through the low-latency queue, which cuts jitter on a busy network
        var tos: Int32 = 0xB8
        setsockopt(sock, IPPROTO_IP, IP_TOS, &tos, socklen_t(MemoryLayout<Int32>.size))
        var d = sockaddr_in()
        d.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        d.sin_family = sa_family_t(AF_INET)
        d.sin_port = port.bigEndian
        inet_pton(AF_INET, ip, &d.sin_addr)
        dest = d

        var halDesc = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        let comp = AudioComponentFindNext(nil, &halDesc)!
        var inU: AudioComponentInstance?
        var outU: AudioComponentInstance?
        AudioComponentInstanceNew(comp, &inU)
        AudioComponentInstanceNew(comp, &outU)
        inputUnit = inU!
        outputUnit = outU!

        // Input unit: enable input bus 1. Its device (the tap's aggregate) is set in start().
        var one: UInt32 = 1
        var zero: UInt32 = 0
        AudioUnitSetProperty(inputUnit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &one, 4)
        AudioUnitSetProperty(inputUnit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &zero, 4)

        // Local playback on MacBook speakers
        var sp = speakers
        AudioUnitSetProperty(outputUnit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &sp,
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
        let fmtSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        AudioUnitSetProperty(inputUnit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, &fmt, fmtSize)
        AudioUnitSetProperty(outputUnit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &fmt, fmtSize)

        var frameSize: UInt32 = 256
        var fsAddr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyBufferFrameSize,
                                                mScope: kAudioObjectPropertyScopeGlobal,
                                                mElement: kAudioObjectPropertyElementMain)
        AudioObjectSetPropertyData(speakers, &fsAddr, 0, nil, 4, &frameSize)
    }

    /// A connected UDP socket skips the route lookup on every packet: measured here 70 µs of CPU per packet against
    /// 145 µs with sendto, and the sender sends 375 a second
    func connectToMini() {
        var d = dest
        connected = withUnsafePointer(to: &d) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        } == 0
    }

    /// A connected socket is tied to the address this Mac had when it was connected. After a change of network or a new
    /// address from the router every send fails, and the mini stayed silent until a restart. So when the sends keep
    /// failing the socket is connected anew (which also picks the new address), once a second until they pass.
    /// What the receiver answered to the hellos: "DAUR" and one byte, 1 when it plays
    func readAnswers() -> [Bool] {
        guard connected else { return [] }
        var answers: [Bool] = []
        var buf = [UInt8](repeating: 0, count: 8)
        while true {
            let n = recv(sock, &buf, buf.count, MSG_DONTWAIT)
            if n < 0 { return answers }
            if n == 5 && buf[0] == 0x44 && buf[1] == 0x41 && buf[2] == 0x55 && buf[3] == 0x52 { answers.append(buf[4] == 1) }
        }
    }

    /// Tells the mini this Mac is still here, also while nothing plays: after 30 s without a word the receiver gives
    /// the mini's sound back (a sleeping or departed MacBook must not keep it)
    func sayHello() {
        let hello: [UInt8] = [0x44, 0x41, 0x55, 0x48]       // "DAUH"
        hello.withUnsafeBytes { transmit($0.baseAddress!, size: 4) }
    }

    func checkConnection() {
        guard sendFailures >= 20 else {
            if linkDown && sendFailures == 0 {
                linkDown = false
                logLine("sending to the mini works again")
            }
            return
        }
        if !linkDown {
            linkDown = true
            logLine("sending to the mini fails (\(String(cString: strerror(sendError)))): connecting anew")
        }
        connectToMini()
    }

    /// The capture's input unit does not convert sample rates: with the speakers switched to another rate (Audio MIDI
    /// Setup, a music app) it delivers nothing, and a new tap alone does not help.
    func ensureSampleRate() {
        let speakers = deviceForUID(speakersUID)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var rate = 0.0
        var size = UInt32(MemoryLayout<Double>.size)
        guard AudioObjectGetPropertyData(speakers, &addr, 0, nil, &size, &rate) == noErr, rate != 48_000 else { return }
        var wanted = 48_000.0
        let status = AudioObjectSetPropertyData(speakers, &addr, 0, nil, size, &wanted)
        // The change is made in the background; the capture must not start before it
        var now = rate
        for _ in 0..<20 where now != 48_000 {
            usleep(50_000)
            AudioObjectGetPropertyData(speakers, &addr, 0, nil, &size, &now)
        }
        logLine("speakers at \(Int(rate)) Hz, set back to 48000 Hz: status \(status), now \(Int(now)) Hz")
    }

    func start() {
        ensureSampleRate()
        connectToMini()
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()

        // 1. Local output first: this process must have an audio object before the tap is made,
        //    so the tap can leave out our own playback.
        var outCB = AURenderCallbackStruct(
            inputProc: { refCon, _, _, _, frames, ioData -> OSStatus in
                guard let ioData = ioData else { return noErr }
                let s = Unmanaged<Sender>.fromOpaque(refCon).takeUnretainedValue()
                let abl = UnsafeMutableAudioBufferListPointer(ioData)
                if let buf = abl.first, let p = buf.mData?.assumingMemoryBound(to: Float.self) {
                    s.local.read(into: p, frames: Int(frames))
                    let target = s.gains.localGain()
                    for i in 0..<Int(frames) {
                        s.currentLocalGain += (target - s.currentLocalGain) * 0.004
                        p[i * 2] *= s.currentLocalGain
                        p[i * 2 + 1] *= s.currentLocalGain
                    }
                    s.localHighPass.process(p, frames: Int(frames))
                    s.localLimiter.process(p, frames: Int(frames))
                    for i in 0..<(Int(frames) * 2) { s.localPeak = max(s.localPeak, abs(p[i])) }
                }
                return noErr
            },
            inputProcRefCon: selfPtr
        )
        AudioUnitSetProperty(outputUnit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &outCB,
                             UInt32(MemoryLayout<AURenderCallbackStruct>.size))
        AudioUnitInitialize(outputUnit)
        AudioOutputUnitStart(outputUnit)

        // 2. System audio tap, without Screen Sharing and without this process
        guard let tap = createSystemTap(speakersUID: speakersUID) else {
            fputs("System audio capture failed. Allow System Audio Recording for the app that starts this sender.\n",
                  stderr)
            restoreAndExit(code: 1)       // with route=blackhole the output was already switched: put it back, or the Mac stays silent
        }
        systemTapGlobal = tap

        // 3. Input unit reads the tap's aggregate device
        var aggID = tap.aggregateID
        AudioUnitSetProperty(inputUnit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &aggID,
                             UInt32(MemoryLayout<AudioDeviceID>.size))
        var inCB = AURenderCallbackStruct(
            inputProc: { refCon, flags, ts, bus, frames, _ -> OSStatus in
                let s = Unmanaged<Sender>.fromOpaque(refCon).takeUnretainedValue()
                return s.capture(flags: flags, ts: ts, bus: bus, frames: frames)
            },
            inputProcRefCon: selfPtr
        )
        AudioUnitSetProperty(inputUnit, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0, &inCB,
                             UInt32(MemoryLayout<AURenderCallbackStruct>.size))
        AudioUnitInitialize(inputUnit)
        AudioOutputUnitStart(inputUnit)
    }

    func setCapturing(_ on: Bool) {
        guard on != capturing else { return }
        capturing = on
        // The local output runs only with the capture: left running it kept the speakers on and the Mac awake
        if on {
            AudioOutputUnitStart(outputUnit)
            AudioOutputUnitStart(inputUnit)
        } else {
            AudioOutputUnitStop(inputUnit)
            cutQueuedSound()
            AudioOutputUnitStop(outputUnit)
        }
    }

    var helperInCall = false       // the Screen Sharing helper has a microphone running: see updateSharingMute

    /// A fresh tap and aggregate device under the input unit (see CaptureWatchdog.swift). The new tap is made while the
    /// old one still mutes the apps, and Screen Sharing's mute tap stays as it is, so nothing is heard twice or echoes.
    func rebuildTap() {
        guard let old = systemTapGlobal else { return }
        ensureSampleRate()
        let began = DispatchTime.now().uptimeNanoseconds
        func ms(_ since: UInt64) -> Int { Int((DispatchTime.now().uptimeNanoseconds - since) / 1_000_000) }
        guard let tap = replaceMainTap(old) else {
            logLine("tap rebuild failed: the old tap stays")
            return
        }
        let made = ms(began)
        let stopped = DispatchTime.now().uptimeNanoseconds
        AudioOutputUnitStop(inputUnit)
        if capturing { cutQueuedSound() }       // the apps are unmuted until the new tap is read: no delayed copy on top
        AudioUnitUninitialize(inputUnit)
        var aggID = tap.aggregateID
        AudioUnitSetProperty(inputUnit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &aggID,
                             UInt32(MemoryLayout<AudioDeviceID>.size))
        AudioUnitInitialize(inputUnit)
        systemTapGlobal = tap
        if capturing { AudioOutputUnitStart(inputUnit) }
        let gap = ms(stopped)
        destroyMainTap(old)
        logLine("new tap made in \(made) ms, capture off for \(gap) ms, old one released after \(ms(began)) ms")
    }

    func takeGatePeak() -> Float {
        let p = gatePeak
        gatePeak = 0
        return p
    }

    func capture(flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
                 ts: UnsafePointer<AudioTimeStamp>,
                 bus: UInt32,
                 frames: UInt32) -> OSStatus {
        let n = Int(frames)
        guard n > 0, n <= 4096 else { return noErr }
        return inBuf.withUnsafeMutableBufferPointer { buf -> OSStatus in
            var abl = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(mNumberChannels: 2,
                                      mDataByteSize: UInt32(n * 8),
                                      mData: UnsafeMutableRawPointer(buf.baseAddress))
            )
            let st = AudioUnitRender(inputUnit, flags, ts, bus, frames, &abl)
            guard st == noErr, let base = buf.baseAddress else { return st }
            process(base, n)
            return noErr
        }
    }

    func process(_ src: UnsafeMutablePointer<Float>, _ n: Int) {
        framesCaptured += Int64(n)
        removeBrokenSamples(src, count: n * 2)
        for i in 0..<(n * 2) {
            inSumSq += Double(src[i] * src[i])
            inPeak = max(inPeak, abs(src[i]))
            gatePeak = max(gatePeak, abs(src[i]))
        }
        inSamples += Double(n * 2)

        // Same gain for both outputs, so they stay level with each other
        leveler.process(src, frames: n)

        // While comparing levels, the noise replaces the captured audio on both paths
        var localSrc = UnsafePointer(src)
        var miniSrc = UnsafePointer(src)
        if testMode != 0 {
            test.fill(local: testLocal, mini: testMini, frames: n,
                      mode: testMode == 1 ? .alternate : (testMode == 2 ? .both : .calibration))
            localSrc = UnsafePointer(testLocal)
            miniSrc = UnsafePointer(testMini)
        }

        let start = inputIndex
        inputIndex += Int64(n)
        local.write(start: start, frames: n, localSrc)

        let room = stage.count / 2 - stageFrames
        let m = min(n, room)
        for i in 0..<(m * 2) {
            stage[stageFrames * 2 + i] = miniSrc[i]
        }
        stageFrames += m
        while stageFrames >= 256 {
            sendPacket()
        }
    }

    func transmit(_ bytes: UnsafeRawPointer, size: Int? = nil) {
        let count = size ?? packetSize
        let sent: Int
        if connected {
            sent = send(sock, bytes, count, 0)
        } else {
            sent = withUnsafePointer(to: &dest) { dp in
                dp.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    sendto(sock, bytes, count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        if sent < 0 {
            sendError = errno
            sendFailures += 1
        } else {
            sendFailures = 0
        }
    }

    /// The tap stops being read, so the apps play for themselves again. What is still queued for the speakers, here and
    /// on the mini, would play over them: the same sound twice, about 150 ms apart. This drops it here and tells the mini
    /// with a packet that is only a header (an older receiver ignores it). Sent twice, as UDP may lose one.
    func cutQueuedSound() {
        local.flush()
        var header = [UInt8](repeating: 0, count: 16)
        header[0] = 0x44
        header[1] = 0x41
        header[2] = 0x55
        header[3] = 0x32
        let idx = UInt64(nextSend).bigEndian
        withUnsafeBytes(of: idx) { for k in 0..<8 { header[8 + k] = $0[k] } }
        header.withUnsafeBytes {
            transmit($0.baseAddress!, size: 16)
            transmit($0.baseAddress!, size: 16)
        }
    }

    func sendPacket() {
        let target = gains.miniGain()
        pkt[0] = 0x44
        pkt[1] = 0x41
        pkt[2] = 0x55
        pkt[3] = 0x32
        let s = seq.bigEndian
        withUnsafeBytes(of: s) { for k in 0..<4 { pkt[4 + k] = $0[k] } }
        seq &+= 1
        let idx = UInt64(nextSend).bigEndian
        withUnsafeBytes(of: idx) { for k in 0..<8 { pkt[8 + k] = $0[k] } }
        for frame in 0..<256 {
            currentMiniGain += (target - currentMiniGain) * 0.004
            scratch[frame * 2] = stage[frame * 2] * currentMiniGain
            scratch[frame * 2 + 1] = stage[frame * 2 + 1] * currentMiniGain
        }
        scratch.withUnsafeMutableBufferPointer {
            miniHighPass.process($0.baseAddress!, frames: 256)
            miniLimiter.process($0.baseAddress!, frames: 256)
        }
        for i in 0..<(256 * 2) {
            let v = scratch[i]
            outPeak = max(outPeak, abs(v))
            let u = UInt16(bitPattern: dither.int16(v))
            pkt[16 + i * 2] = UInt8(u & 0xff)
            pkt[16 + i * 2 + 1] = UInt8(u >> 8)
        }
        // Every packet goes out twice, the second copy two packets (about 10 ms) later. The receiver
        // indexes frames, so a duplicate is harmless, and a packet lost on Wi-Fi is usually still
        // recovered inside the receiver's 120 ms buffer instead of becoming a click.
        let slot = packetsSent % 3
        pkt.withUnsafeBytes { raw in
            transmit(raw.baseAddress!)
            history.withUnsafeMutableBytes { $0.baseAddress!.advanced(by: slot * packetSize).copyMemory(from: raw.baseAddress!, byteCount: packetSize) }
        }
        if packetsSent >= 2 {
            history.withUnsafeBytes { transmit($0.baseAddress!.advanced(by: ((slot + 1) % 3) * packetSize)) }
        }
        packetsSent += 1

        let rest = stageFrames - 256
        if rest > 0 {
            for i in 0..<(rest * 2) {
                stage[i] = stage[256 * 2 + i]
            }
        }
        stageFrames = rest
        nextSend += 256
    }

    func applyControl(_ text: String, lastDelay: inout Int) {
        var miniDb: Float = 0
        var localDb: Float = 0
        var boostDb: Float = 0
        var autolevel = false
        var gating = true
        var pausing = true
        var miniOn = true
        var miniCeilingDb: Float = -6      // the loudest peak each speaker is asked for; above it the limiter holds
        var localCeilingDb: Float = -3
        var delay = lastDelay
        for line in text.split(separator: "\n") {
            let kv = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard kv.count == 2 else { continue }
            switch kv[0] {
            case "mini_db": miniDb = max(-40, min(12, Float(kv[1]) ?? 0))
            case "local_db": localDb = max(-40, min(12, Float(kv[1]) ?? 0))
            case "boost_db": boostDb = max(0, min(12, Float(kv[1]) ?? 0))
            case "autolevel": autolevel = (Int(kv[1]) ?? 0) != 0
            case "mini_on": miniOn = (Int(kv[1]) ?? 1) != 0
            case "mini_ceiling_db": miniCeilingDb = max(-24, min(0, Float(kv[1]) ?? -6))
            case "local_ceiling_db": localCeilingDb = max(-24, min(0, Float(kv[1]) ?? -3))
            case "capture": gating = kv[1] != "always"
            case "pause_calls": pausing = (Int(kv[1]) ?? 1) != 0
            case "local_delay_ms": delay = Int(kv[1]) ?? lastDelay
            default: break
            }
        }
        leveler.enabled = autolevel
        miniLimiter.ceiling = dbToGain(miniCeilingDb)
        localLimiter.ceiling = dbToGain(localCeilingDb)
        gatingEnabled = gating
        pauseForCalls = pausing
        miniWanted = miniOn
        gains.set(mini: miniOn ? powf(10, miniDb / 20) : 0, local: powf(10, localDb / 20), boost: powf(10, boostDb / 20))
        if delay != lastDelay {
            local.setTarget(max(0, delay) * 48)
            lastDelay = delay
        }
    }
}

// MARK: Setup

func deviceForUID(_ uid: String) -> AudioDeviceID {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
                                          mScope: kAudioObjectPropertyScopeGlobal,
                                          mElement: kAudioObjectPropertyElementMain)
    var cfUID = uid as CFString
    var dev = AudioDeviceID(0)
    var size = UInt32(MemoryLayout<AudioDeviceID>.size)
    withUnsafeMutablePointer(to: &cfUID) { q in
        _ = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr,
                                       UInt32(MemoryLayout<CFString>.size), q, &size, &dev)
    }
    return dev
}

/// The built-in speakers, found by their fixed UID. (Matching the name "Speakers" alone would also catch a
/// monitor's or a dock's speakers.)
func builtInSpeakers() -> AudioDeviceID? {
    let all = allDevices()
    return all.first(where: { deviceUIDOf($0) == "BuiltInSpeakerDevice" })
        ?? all.first(where: { deviceName($0).contains("Speakers") })
}

/// Puts the MacBook's own sound back: the output that was in use before, and the volumes
func applyRestore(_ state: RestoreState) {
    if let bh = allDevices().first(where: { deviceName($0) == "BlackHole 2ch" }) {
        setVolumeScalar(bh, state.blackHoleVolume)
    }
    let speakers = builtInSpeakers()
    if let sp = speakers { setVolumeScalar(sp, state.speakersVolume) }
    let back = deviceForUID(state.previousOutputUID)
    if back != 0 {
        setDefaultOutputDevice(back)
    } else if let sp = speakers {
        setDefaultOutputDevice(sp)
    }
}

let statePath = (controlPath as NSString).deletingLastPathComponent + "/state"

/// Restores from a state file left by a sender that died without cleaning up. Returns true if it did something.
@discardableResult
func restoreLeftovers() -> Bool {
    if let text = try? String(contentsOfFile: statePath, encoding: .utf8), let state = RestoreState(text: text) {
        applyRestore(state)
        try? FileManager.default.removeItem(atPath: statePath)
        return true
    }
    // No usable state, but the output is still the silent BlackHole: go back to the speakers
    if let bh = allDevices().first(where: { deviceName($0) == "BlackHole 2ch" }), defaultOutputDevice() == bh,
       let sp = builtInSpeakers() {
        setDefaultOutputDevice(sp)
        return true
    }
    return false
}

// `DualAudioSender --restore`: used by dualaudio.sh and the menu app after a sender that did not exit cleanly
// (with route=blackhole, and to clear a BlackHole output left by an older version)
if args.count > 1 && args[1] == "--restore" {
    print(restoreLeftovers() ? "restored the MacBook output" : "nothing to restore")
    exit(0)
}

let controlAtStart = (try? String(contentsOfFile: controlPath, encoding: .utf8)) ?? ""
let useBlackHole = controlAtStart.split(separator: "\n").contains("route=blackhole")

let devices = allDevices()
let blackHoleDevice = devices.first(where: { deviceName($0) == "BlackHole 2ch" })
guard let spID = builtInSpeakers(), !useBlackHole || blackHoleDevice != nil else {
    fputs("Error: MacBook Speakers (or BlackHole 2ch for route=blackhole) not found\n", stderr)
    exit(1)
}

// A state file means the last sender did not exit cleanly, or an older version left BlackHole as the output
restoreLeftovers()

var blackholeID: AudioDeviceID = blackHoleDevice ?? 0
var speakersID: AudioDeviceID = spID
/// The device whose volume and mute are the master level: the speakers' own (native), or BlackHole's (the keys then
/// drive BlackHole)
let masterDevice: AudioDeviceID = useBlackHole ? blackHoleDevice! : spID

var restoreState: RestoreState?
if useBlackHole, let bh = blackHoleDevice {
    // The system output is BlackHole (silent) while running; on exit the previous output and the volumes are restored.
    var previousDefaultOutput = defaultOutputDevice()
    if previousDefaultOutput == bh || !allDevices().contains(previousDefaultOutput) {
        previousDefaultOutput = spID
    }
    // Hardware volume stays at 1.0 and all levels are digital: the speakers' scale is 4 dB per 6%, so a cap of 0.9
    // cost 6.4 dB. The limiter keeps the digital signal below full scale.
    let state = RestoreState(previousOutputUID: deviceUIDOf(previousDefaultOutput),
                             blackHoleVolume: volumeScalar(bh), speakersVolume: volumeScalar(spID))
    restoreState = state
    try? state.text.write(toFile: statePath, atomically: true, encoding: .utf8)
    setDefaultOutputDevice(bh)
    setVolumeScalar(spID, 1.0)
    setMute(spID, 0)
}

func restoreAndExit(code: Int32 = 0) -> Never {
    if let t = systemTapGlobal {
        destroySystemTap(t)         // apps are unmuted again the moment the tap is gone
    }
    if let state = restoreState {
        applyRestore(state)
        try? FileManager.default.removeItem(atPath: statePath)
    }
    exit(code)
}

// Signals are handled on the main queue: a signal handler proper may not call into CoreAudio
signal(SIGHUP, SIG_IGN)
signal(SIGTERM, SIG_IGN)
signal(SIGINT, SIG_IGN)
let signalSources: [DispatchSourceSignal] = [SIGTERM, SIGINT].map { sig in
    let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    source.setEventHandler {
        logLine("stopped by \(sig == SIGTERM ? "SIGTERM (switched off, or the Mac is shutting down)" : "SIGINT")")
        restoreAndExit()
    }
    source.resume()
    return source
}

let sender = Sender(speakers: spID, ip: miniIP, port: miniPort)
// Native: the speakers' own volume already scales what the MacBook plays, so only the Mac mini follows the master digitally
sender.gains.setLocalFollowsMaster(useBlackHole)
var lastDelay = 125
var lastControl = controlAtStart
sender.gains.setMaster(masterGain(masterDevice))
if !lastControl.isEmpty {
    sender.applyControl(lastControl, lastDelay: &lastDelay)
}
sender.start()

let volumeChanged: AudioObjectPropertyListenerBlock = { _, _ in
    sender.gains.setMaster(masterGain(masterDevice))
}
var volumeAddress = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyVolumeScalar,
                                               mScope: kAudioDevicePropertyScopeOutput,
                                               mElement: kAudioObjectPropertyElementMain)
var muteAddress = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyMute,
                                             mScope: kAudioDevicePropertyScopeOutput,
                                             mElement: kAudioObjectPropertyElementMain)
AudioObjectAddPropertyListenerBlock(masterDevice, &volumeAddress, DispatchQueue.main, volumeChanged)
AudioObjectAddPropertyListenerBlock(masterDevice, &muteAddress, DispatchQueue.main, volumeChanged)

// Level meter for the menu: peak sent to the mini and how far the limiters pulled the gain down
let meterPath = (controlPath as NSString).deletingLastPathComponent + "/meter"
var limitSinceStats: Float = 1
// Written in place, always the same size. A new file four times a second (what an atomic write makes) added up to
// 2 GB of disk writes in 14 hours, which macOS reported as excessive.
let meterSize = 1024
let meterFile = open(meterPath, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o644)

func writeMeter(_ text: String) {
    var bytes = Array(text.utf8.prefix(meterSize))
    bytes += [UInt8](repeating: 0x0A, count: meterSize - bytes.count)
    _ = pwrite(meterFile, bytes, meterSize, 0)
}

// Level comparison: the menu writes the mode ("alt" or "both") into this file. It switches itself off
// after 30 s, so noise cannot stay on if the menu is closed.
let testPath = (controlPath as NSString).deletingLastPathComponent + "/test"
var testSince: Date?

func pollTest() {
    let word = (try? String(contentsOfFile: testPath, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
    var mode = word == "alt" ? 1 : (word == "both" ? 2 : (word == "cal" ? 3 : 0))
    if mode != 0 {
        if testSince == nil {
            testSince = Date()
            logLine("level test on (\(word ?? ""))")
        } else if Date().timeIntervalSince(testSince!) > 30 {
            try? FileManager.default.removeItem(atPath: testPath)
            mode = 0
        }
    }
    if mode == 0 && testSince != nil {
        testSince = nil
        logLine("level test off")
    }
    if mode != 0 && sender.testMode != mode { sender.test = TestSignal() }     // every test starts from its beginning
    // The calibration sequence plays at the keys' level, as music does; only with BlackHole as the master is it fixed
    sender.gains.setFixedMaster(mode == 3 && useBlackHole)
    sender.testMode = mode
}

let controlTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { _ in
    pollTest()
    // Poll as a fallback if the driver misses a volume or mute notification. One read serves the gain and the meter.
    let master = masterGain(masterDevice)
    sender.gains.setMaster(master)

    let depth = min(sender.miniLimiter.takeDeepestGain(), sender.localLimiter.takeDeepestGain())
    limitSinceStats = min(limitSinceStats, depth)
    let miniPeakDb = 20 * log10(max(Double(sender.outPeak), 1e-6))
    let localPeakDb = 20 * log10(max(Double(sender.localPeak), 1e-6))
    sender.outPeak = 0
    sender.localPeak = 0
    let masterDb = 20 * log10(max(Double(master), 1e-6))
    let meter = String(format: "peak_mini_db=%.1f\npeak_local_db=%.1f\nlimit_db=%.1f\nlevel_db=%.1f\nmaster_db=%.1f\ncapturing=%d\npersistent=%@\ncall=%d\nelsewhere=%d\nholder=%@\n",
                       miniPeakDb, localPeakDb, 20 * log10(max(Double(depth), 1e-6)), sender.leveler.gainDb, masterDb,
                       sender.capturing ? 1 : 0, persistentHolderName(), callDetector.active && sender.pauseForCalls ? 1 : 0, outputElsewhere ? 1 : 0,
                       holdingAwake(now: Date().timeIntervalSinceReferenceDate))
    writeMeter(meter)

    guard let text = try? String(contentsOfFile: controlPath, encoding: .utf8), text != lastControl else { return }
    lastControl = text
    sender.applyControl(text, lastDelay: &lastDelay)
    logLine("control applied: \(text.replacingOccurrences(of: "\n", with: " "))")
}
// One line per 5 s while there is something to report (sound, a counter that moved, a change of state), else one per
// 30 s: an idle sender wrote 2.6 MB of identical lines a day
var statsQuietTicks = 0
var lastStatsCounters = (underruns: 0, overruns: 0, skips: 0)
var lastStatsCapturing = true
let statsTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { _ in
    let s = sender.local.stats()
    let inDb = sender.inSamples > 0 ? 10 * log10(max(sender.inSumSq / sender.inSamples, 1e-12)) : -120
    let peakDb = 20 * log10(max(Double(sender.inPeak), 1e-6))
    let limitDb = 20 * log10(max(Double(limitSinceStats), 1e-6))
    sender.inSumSq = 0
    sender.inSamples = 0
    sender.inPeak = 0
    limitSinceStats = 1
    let changed = inDb > -90 || s.underruns != lastStatsCounters.underruns || s.overruns != lastStatsCounters.overruns
        || s.skips != lastStatsCounters.skips
        || sender.capturing != lastStatsCapturing
    lastStatsCounters = (s.underruns, s.overruns, s.skips)
    lastStatsCapturing = sender.capturing
    statsQuietTicks += 1
    guard changed || statsQuietTicks >= 6 else { return }
    statsQuietTicks = 0
    var clock = tm()
    var seconds = time(nil)
    localtime_r(&seconds, &clock)
    let held = holderNames()
    print(String(format: "sent=%d captured=%.1f dB peak=%.1f dB limiter=%.1f dB auto=%.1f dB master=%.1f dB local_underruns=%d local_overruns=%d local_skips=%d local_fill=%.1f ms at=%02d:%02d:%02d",
                 sender.packetsSent, inDb, peakDb, limitDb, sender.leveler.gainDb, 20 * log10(max(Double(masterGain(masterDevice)), 1e-6)), s.underruns, s.overruns, s.skips, s.fillMs,
                 clock.tm_hour, clock.tm_min, clock.tm_sec) + (held.isEmpty ? "" : " held=\(held)"))
    fflush(stdout)
}
// Screen Sharing's audio helper can appear at any time (a new session, a reconnect)
let tapTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
    if let t = systemTapGlobal { refreshTapExclusions(t) }
    updateSharingMute(refresh: true)
}
_ = tapTimer

// MARK: Capture gate
// Meeting detectors take a process with live audio input for a call, and a capture is audio input. Measured on this
// Mac: even a 120 ms look every 0.8 s was enough for a meeting detector to start showing a call. So in silence the
// capture sleeps completely, with no probes, and wakes only when a process that was not playing starts to (found by
// looking at the processes, within 0.2 s for apps that have played before and 1 s for others; the audio server sends
// no notification for it). Whether sound is playing while awake is judged by the level actually
// captured, because a browser keeps its audio output open even when nothing plays.
//
// A process that keeps its output open while nothing sounds (Safari with a video page open) gives no "started
// playing" event when the sound begins, and sleeping on its silence lost that sound on the Mac mini (measured: the
// tap hears Safari at once when forced awake). So the capture sleeps only when no process has its output open; the
// level decides nothing while one has. The tap only mutes what it is reading (mutedWhenTapped), so nothing is ever
// silenced. `capture=always` (the panel switch) captures all the time instead.

var gate = CaptureGate(holdSeconds: 4, capturing: true, now: Date().timeIntervalSinceReferenceDate)
var watchedProcesses = Set<AudioObjectID>()
var knownPlaying = Set<AudioObjectID>()
var wakeRequested = false
var playingSince: [AudioObjectID: Double] = [:]      // when each process was first seen with its output running
var callDetector = CallDetector()
var miniPresence = MiniPresence(now: Date().timeIntervalSinceReferenceDate)
var lastRevive = 0.0
var sharingMuted = false

/// Screen Sharing plays the Mac mini's sound back on this Mac, a moment late. That copy is muted while the mini plays
/// the sound on its own speakers (also with nothing playing here: the mini's own video was heard twice), and while the
/// capture runs. FaceTime and iPhone calls come through the same system process: with its microphone running it is a
/// call, which must be heard. `refresh` looks for a helper that has appeared since.
func updateSharingMute(refresh: Bool = false) {
    let miniPlays = !miniOut && miniPresence.heard && !outputElsewhere
    let wanted = !useBlackHole && !sender.helperInCall && (sender.capturing || miniPlays)
    guard wanted != sharingMuted || refresh, let t = systemTapGlobal else { return }
    sharingMuted = wanted
    setSharingMuted(t, wanted)
}

/// Reads the receiver's answers. While the mini takes no part the capture stays off and the MacBook plays for itself;
/// after a long silence (the mini restarted) the receiver is started again.
func pollMini(now: Double) {
    var changed = false
    for playing in sender.readAnswers() where miniPresence.answer(playing: playing, now: now) { changed = true }
    if miniPresence.tick(now: now) { changed = true }
    if changed { logLine(miniPresence.present ? "the mini takes part again" : "the mini takes no part") }
    if miniPresence.silent(now: now) > 15 && now - lastRevive > 30 {
        lastRevive = now
        let script = Process()
        script.executableURL = URL(fileURLWithPath: args[0]).deletingLastPathComponent().appendingPathComponent("dualaudio.sh")
        script.arguments = ["revive"]
        try? script.run()
    }
}
var watchdog = CaptureWatchdog()
// The default output is not the built-in speakers (AirPods, a monitor, a dock): the tap, the volume keys and the
// MacBook playback are tied to the speakers, so DualAudio steps aside and the system plays on that device itself
var outputElsewhere = false

func pollOutputDevice() {
    let elsewhere = !useBlackHole && defaultOutputDevice() != speakersID
    guard elsewhere != outputElsewhere else { return }
    outputElsewhere = elsewhere
    logLine(elsewhere ? "output moved away from the speakers: the capture steps aside" : "output back on the speakers")
}
var callers = Set<AudioObjectID>()                   // apps seen with their microphone and their output running together

/// An app with its microphone and its output both running is in a call: DualAudio steps aside (see CallDetector.swift).
/// Reads the flags the listeners keep, so it costs no calls to the audio server.
func pollCall() {
    let me = getpid()
    let now = Date().timeIntervalSinceReferenceDate
    callers.formIntersection(watchedProcesses)
    var sees = false
    var micOpen = false
    for o in inputRunning where info(o).pid != me {
        if callers.contains(o) { micOpen = true }
        if outputRunning.contains(o), !isNotACallApp(bundle: info(o).bundle) {
            sees = true
            callers.insert(o)
        }
    }
    let stillPlaying = callers.contains { outputRunning.contains($0) }
    if callDetector.update(sees: sees, micStillOpen: micOpen, stillPlaying: stillPlaying, now: now) {
        logLine("call \(callDetector.active ? "started: the capture steps aside" : "ended")")
    }
}

/// Which apps have audio output running, from the flags the listeners keep; one that has just started wakes the capture
func pollPlaying() {
    let me = getpid()
    let now = Date().timeIntervalSinceReferenceDate
    var playing = Set<AudioObjectID>()
    for o in outputRunning {
        let i = info(o)
        if !isExcludedFromTap(bundle: i.bundle, pid: i.pid, me: me) { playing.insert(o) }
    }
    if !playing.subtracting(knownPlaying).isEmpty {
        wakeRequested = true
        watchdog.newAppPlaying()
    }
    knownPlaying = playing
    playingSince = playingSince.filter { playing.contains($0.key) }
    for o in playing where playingSince[o] == nil { playingSince[o] = now }
}

/// The name of a process for the panel and the log ("Safari" for WebKit's audio process, else the last part of the bundle id)
var appNames: [AudioObjectID: String] = [:]
func shortAppName(_ o: AudioObjectID) -> String {
    if let name = appNames[o] { return name }
    let bundle = info(o).bundle
    let name = bundle.contains("WebKit") ? "Safari" : String(bundle.split(separator: ".").last ?? "app")
    appNames[o] = name
    return name
}

/// The apps that have their output open right now, sorted, for the log and the panel
func holderNames() -> String {
    Array(Set(knownPlaying.map { shortAppName($0) })).sorted().joined(separator: ", ")
}

/// An app that has kept its audio output open for a long time while the capture sleeps. It gives no "started playing"
/// event, so its sound would not reach the Mac mini; the panel suggests capturing all the time then.
func persistentHolderName() -> String {
    guard !sender.capturing, sender.gatingEnabled, !callDetector.active, !outputElsewhere, !miniOut else { return "" }
    let now = Date().timeIntervalSinceReferenceDate
    guard let o = playingSince.first(where: { now - $0.value > 20 })?.key else { return "" }
    return shortAppName(o)
}

/// Switched off in the panel, or the receiver says (or its silence says) that it plays nothing
var miniOut: Bool { !sender.miniWanted || !miniPresence.present }

var lastHeardAt = Date().timeIntervalSinceReferenceDate
var reportedHolders = ""

/// The apps that keep the capture awake with nothing to hear: while it listens, a meeting detector sees an app with
/// audio input. Said in the log once per change, and in the panel, so it is clear why a meeting detector sees a call.
func holdingAwake(now: Double) -> String {
    guard sender.capturing, sender.testMode == 0, !knownPlaying.isEmpty, now - lastHeardAt > 15 else { return "" }
    return holderNames()
}

func evaluateCapture() {
    defer { updateSharingMute() }
    let now = Date().timeIntervalSinceReferenceDate
    // -70 dBFS: above the noise of an idle app, far below any sound. A test sound is generated inside the capture
    // callback, so the capture has to run while one plays.
    let heard = sender.takeGatePeak() > 0.0003
    let helperInCall = inputRunning.contains { isScreenSharingAudio(bundle: info($0).bundle) }
    if helperInCall != sender.helperInCall {
        sender.helperInCall = helperInCall
        logLine(helperInCall ? "a call through the Screen Sharing helper: not muted" : "the Screen Sharing helper's microphone is off")
    }
    if heard { lastHeardAt = now }
    // In a call, on another output, or without the mini, the system plays by itself: no delay, no second copy
    let solo = miniOut && sender.testMode == 0
    let inCall = (callDetector.active && sender.pauseForCalls) || outputElsewhere || solo
    // Any app with its output open should be heard; whether silence means a dead tap is the watchdog's business
    let expectSound = !inCall && !knownPlaying.isEmpty && sender.testMode == 0
    let verdict = watchdog.update(capturing: sender.capturing, expectSound: expectSound, heard: heard,
                                  frames: sender.framesCaptured, now: now)
    switch verdict.outcome {
    case .recovered?: logLine("new tap hears sound again: the old one was deaf")
    case .stillSilent?: logLine("new tap changed nothing: \(knownPlaying.isEmpty ? "nothing plays any more" : "\(holderNames()) hold(s) the output and play nothing")")
    case nil: break
    }
    if let reason = verdict.reason {
        switch reason {
        case .deaf: logLine("capture deaf: \(holderNames()) play(s) but nothing arrives, new tap")
        case .stalled: logLine(String(format: "capture stalled: no audio frames for %.1f s, new tap", watchdog.stallAfter))
        }
        sender.rebuildTap()
        watchdog.tapReplaced(now: now)
    }
    let holders = holdingAwake(now: now)
    if holders != reportedHolders {
        reportedHolders = holders
        logLine(holders.isEmpty ? "the capture has something to hear again" : "capture awake with nothing to hear: \(holders) keep(s) the output open")
    }
    // In these the capture stays off, whatever else plays
    if inCall {
        wakeRequested = false
        if sender.capturing {
            sender.setCapturing(false)
            gate = CaptureGate(holdSeconds: 4, capturing: false, now: now)
            logLine("capture asleep: \(outputElsewhere ? "output elsewhere" : (solo ? "no mini" : "call"))")
        }
        return
    }
    if !sender.gatingEnabled {
        if !sender.capturing {
            sender.setCapturing(true)
            gate = CaptureGate(holdSeconds: 4, capturing: true, now: now)
        }
        return
    }
    // An app with its output open (Safari's video before the sound starts, after an ad, after a pause) gives no event
    // when the sound begins, so while one is open the capture stays awake. Asleep is only when no app has output open.
    let held = !knownPlaying.isEmpty
    let active = heard || held || wakeRequested || sender.testMode != 0
    wakeRequested = false
    if gate.update(playing: active, now: now) {
        sender.setCapturing(gate.capturing)
        logLine("capture \(gate.capturing ? "awake" : "asleep")")
    }
}

// Which processes have audio running is read by looking: the audio server sends no notification when a process starts
// or stops playing (measured: a listener on "is running output" and "is running input" stayed silent for a new
// process, whose flags are still 0 when its object appears and flip a moment later; only the process list changes).
// A look costs about a millisecond per process and the audio server may be slow, so it is made on a background
// queue and the main thread only takes the answer. Apps that have played before are looked at five times a second
// (they start and stop playing again and again, and the first second of a sound is lost to the Mac mini until the
// capture wakes), every process once a second, and a process that has just appeared every 0.15 s for two seconds.
var outputRunning = Set<AudioObjectID>()
var inputRunning = Set<AudioObjectID>()
var everPlayed = Set<AudioObjectID>()
let scanQueue = DispatchQueue(label: "dualaudio.scan", qos: .utility)
var scanBusy = false
var fastScanBusy = false

/// Looks at the flags of `objects` (output only for the fast look) and takes the answer on the main thread
func scanFlags(of objects: [AudioObjectID], input: Bool, fast: Bool = false) {
    if fast ? fastScanBusy : scanBusy { return }
    if fast { fastScanBusy = true } else { scanBusy = true }
    scanQueue.async {
        var output: [AudioObjectID: Bool] = [:]
        var mic: [AudioObjectID: Bool] = [:]
        for o in objects {
            output[o] = processIsRunningOutput(o)
            if input { mic[o] = processIsRunningInput(o) }
        }
        DispatchQueue.main.async {
            if fast { fastScanBusy = false } else { scanBusy = false }
            for (o, running) in output where watchedProcesses.contains(o) {
                if running {
                    outputRunning.insert(o)
                    everPlayed.insert(o)
                } else {
                    outputRunning.remove(o)
                }
            }
            for (o, running) in mic where watchedProcesses.contains(o) {
                if running { inputRunning.insert(o) } else { inputRunning.remove(o) }
            }
            pollPlaying()
            evaluateCapture()
        }
    }
}

/// The process list, and a close look at what is new in it
func watchProcesses(initial: Bool = false) {
    let current = Set(processObjectList())
    let added = current.subtracting(watchedProcesses)
    watchedProcesses = current
    outputRunning.formIntersection(current)
    inputRunning.formIntersection(current)
    everPlayed.formIntersection(current)
    forgetProcesses(except: current)
    appNames = appNames.filter { current.contains($0.key) }
    guard !initial, !added.isEmpty else { return }
    for k in 0..<14 {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15 * Double(k)) {
            let now = Array(added.intersection(watchedProcesses))
            if !now.isEmpty { scanFlags(of: now, input: true) }
        }
    }
}

var processListAddress = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList,
                                                    mScope: kAudioObjectPropertyScopeGlobal,
                                                    mElement: kAudioObjectPropertyElementMain)
AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &processListAddress, DispatchQueue.main) { _, _ in
    watchProcesses()
}
watchProcesses(initial: true)
// The first look is taken here, in step: what is already playing at start is not news
for o in watchedProcesses {
    if processIsRunningOutput(o) { outputRunning.insert(o); everPlayed.insert(o) }
    if processIsRunningInput(o) { inputRunning.insert(o) }
}
pollPlaying()
wakeRequested = false
// The output is looked at before the run loop starts and whenever it changes, not only once a second: with AirPods
// chosen, that second muted the apps on them and played their sound on the speakers and the mini
pollOutputDevice()
evaluateCapture()
var defaultOutputAddress = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                                      mScope: kAudioObjectPropertyScopeGlobal,
                                                      mElement: kAudioObjectPropertyElementMain)
AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &defaultOutputAddress, DispatchQueue.main) { _, _ in
    pollOutputDevice()
    evaluateCapture()
}
let gateTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { _ in evaluateCapture() }
var lastProcessTick = Date().timeIntervalSinceReferenceDate
let processTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
    // A tick that comes many seconds late means the Mac slept (or this process was stuck). The tap's aggregate device can
    // be dead after a sleep: the capture then reads silence and, muting what it reads, silences every app.
    let tickNow = Date().timeIntervalSinceReferenceDate
    if tickNow - lastProcessTick > 5 {
        logLine("the Mac was away for \(Int(tickNow - lastProcessTick)) s (sleep): new tap")
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            sender.rebuildTap()
            watchdog.tapReplaced(now: Date().timeIntervalSinceReferenceDate)
        }
        miniPresence.woke(now: tickNow)
    }
    lastProcessTick = tickNow
    sender.sayHello()
    sender.checkConnection()
    pollMini(now: tickNow)
    watchProcesses()
    scanFlags(of: Array(watchedProcesses), input: true)
    pollCall()
    pollOutputDevice()
}
let fastTimer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { _ in
    let known = Array(everPlayed.intersection(watchedProcesses))
    if !known.isEmpty { scanFlags(of: known, input: false, fast: true) }
}
_ = fastTimer
_ = gateTimer
_ = processTimer
_ = controlTimer
_ = statsTimer

print("DualAudioSender: system tap -> MacBook speakers (local) + \(miniIP):\(miniPort)")
fflush(stdout)
RunLoop.main.run()
