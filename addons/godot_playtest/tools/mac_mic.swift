// CoreAudio + AVAudioEngine microphone utility for Godot Playtest Studio (macOS).
// Subcommands:
//   mac_mic devices
//   mac_mic meter --status <path.json> --stop <stop-file> --owner <pid> [--device <uid>]
//   mac_mic test --out <path.wav> [--device <uid>] [--seconds <float>]
//   mac_mic record --dir <session-dir> --owner <pid> [--device <uid>]

import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation
import IOKit

struct InputDeviceInfo: Codable {
    let uid: String
    let name: String
    let channels: Int
    let sampleRate: Double
    let isDefault: Bool
    let muted: Bool
    let volume: Double
    let transport: String
}

struct DevicesReport: Codable {
    let authorization: String
    let defaultUid: String
    let clamshellClosed: Bool
    let devices: [InputDeviceInfo]
}

struct MeterSnapshot: Codable {
    let authorization: String
    let state: String
    let deviceUid: String
    let deviceName: String
    let rmsDb: Double
    let peakDb: Double
    let maxPeakDb: Double
    let recentPeakDb: Double
    let muted: Bool
    let volume: Double
    let transport: String
    let clamshellClosed: Bool
    let heardSignal: Bool
    let lastBufferMs: Int64
    let error: String
    let updatedMs: Int64
}

struct TestResult: Codable {
    let ok: Bool
    let authorization: String
    let deviceUid: String
    let deviceName: String
    let path: String
    let seconds: Double
    let peakDb: Double
    let rmsDb: Double
    let muted: Bool
    let volume: Double
    let clamshellClosed: Bool
    let error: String
}

func isClamshellClosed() -> Bool {
    let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
    guard service != 0 else { return false }
    defer { IOObjectRelease(service) }
    guard let prop = IORegistryEntryCreateCFProperty(service, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0) else {
        return false
    }
    return (prop.takeRetainedValue() as? Bool) ?? false
}

func nowMs() -> Int64 {
    Int64((Date().timeIntervalSince1970 * 1000.0).rounded())
}

func authString(_ status: AVAuthorizationStatus) -> String {
    switch status {
    case .authorized: return "authorized"
    case .notDetermined: return "notDetermined"
    case .denied: return "denied"
    case .restricted: return "restricted"
    @unknown default: return "unknown"
    }
}

func transportName(_ raw: UInt32) -> String {
    switch raw {
    case kAudioDeviceTransportTypeBuiltIn: return "built-in"
    case kAudioDeviceTransportTypeUSB: return "usb"
    case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: return "bluetooth"
    case kAudioDeviceTransportTypeVirtual, kAudioDeviceTransportTypeAggregate: return "virtual"
    case kAudioDeviceTransportTypeHDMI, kAudioDeviceTransportTypeDisplayPort: return "display"
    case kAudioDeviceTransportTypeAirPlay: return "airplay"
    case 0x63636D69: return "iphone" // 'ccmi' Continuity Camera Mic
    default: return "other"
    }
}

func coreAudioString(_ deviceId: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String {
    var addr = AudioObjectPropertyAddress(
        mSelector: selector,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    var cfStr: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    let err = AudioObjectGetPropertyData(deviceId, &addr, 0, nil, &size, &cfStr)
    guard err == noErr, let str = cfStr?.takeRetainedValue() else { return "" }
    return str as String
}

func inputChannelCount(_ deviceId: AudioObjectID) -> Int {
    var addr = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyStreamConfiguration,
        mScope: kAudioDevicePropertyScopeInput,
        mElement: kAudioObjectPropertyElementMain
    )
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(deviceId, &addr, 0, nil, &size) == noErr, size > 0 else { return 0 }
    let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
    defer { raw.deallocate() }
    guard AudioObjectGetPropertyData(deviceId, &addr, 0, nil, &size, raw) == noErr else { return 0 }
    let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
    return list.reduce(0) { $0 + Int($1.mNumberChannels) }
}

func nominalSampleRate(_ deviceId: AudioObjectID) -> Double {
    var addr = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyNominalSampleRate,
        mScope: kAudioDevicePropertyScopeInput,
        mElement: kAudioObjectPropertyElementMain
    )
    var rate: Float64 = 0
    var size = UInt32(MemoryLayout<Float64>.size)
    guard AudioObjectGetPropertyData(deviceId, &addr, 0, nil, &size, &rate) == noErr else { return 0 }
    return rate
}

func deviceTransport(_ deviceId: AudioObjectID) -> String {
    var addr = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyTransportType,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    var val: UInt32 = 0
    var size = UInt32(MemoryLayout<UInt32>.size)
    guard AudioObjectGetPropertyData(deviceId, &addr, 0, nil, &size, &val) == noErr else { return "other" }
    return transportName(val)
}

func deviceMuted(_ deviceId: AudioObjectID) -> Bool {
    for element: UInt32 in [kAudioObjectPropertyElementMain, 1] {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: element
        )
        if AudioObjectHasProperty(deviceId, &addr) {
            var muted: UInt32 = 0
            var size = UInt32(MemoryLayout<UInt32>.size)
            if AudioObjectGetPropertyData(deviceId, &addr, 0, nil, &size, &muted) == noErr {
                return muted != 0
            }
        }
    }
    return false
}

func deviceVolume(_ deviceId: AudioObjectID) -> Double {
    for element: UInt32 in [kAudioObjectPropertyElementMain, 1] {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyVolumeScalar,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: element
        )
        if AudioObjectHasProperty(deviceId, &addr) {
            var vol: Float32 = 1.0
            var size = UInt32(MemoryLayout<Float32>.size)
            if AudioObjectGetPropertyData(deviceId, &addr, 0, nil, &size, &vol) == noErr {
                return Double(vol)
            }
        }
    }
    return 1.0
}

func defaultInputDeviceId() -> AudioObjectID {
    var addr = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultInputDevice,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    var devId: AudioObjectID = kAudioObjectUnknown
    var size = UInt32(MemoryLayout<AudioObjectID>.size)
    _ = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &devId)
    return devId
}

func listInputDevices() -> (defaultId: AudioObjectID, items: [(AudioObjectID, InputDeviceInfo)]) {
    var addr = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDevices,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr, size > 0 else {
        return (kAudioObjectUnknown, [])
    }
    let count = Int(size) / MemoryLayout<AudioObjectID>.size
    var ids = Array<AudioObjectID>(repeating: kAudioObjectUnknown, count: count)
    guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else {
        return (kAudioObjectUnknown, [])
    }
    let defId = defaultInputDeviceId()
    var result: [(AudioObjectID, InputDeviceInfo)] = []
    for devId in ids {
        let ch = inputChannelCount(devId)
        guard ch > 0 else { continue }
        let uid = coreAudioString(devId, kAudioDevicePropertyDeviceUID)
        let name = coreAudioString(devId, kAudioObjectPropertyName)
        guard !uid.isEmpty else { continue }
        let info = InputDeviceInfo(
            uid: uid,
            name: name.isEmpty ? uid : name,
            channels: ch,
            sampleRate: nominalSampleRate(devId),
            isDefault: devId == defId,
            muted: deviceMuted(devId),
            volume: (deviceVolume(devId) * 100.0).rounded() / 100.0,
            transport: deviceTransport(devId)
        )
        result.append((devId, info))
    }
    result.sort { lhs, rhs in
        if lhs.1.isDefault != rhs.1.isDefault { return lhs.1.isDefault }
        return lhs.1.name.localizedCaseInsensitiveCompare(rhs.1.name) == .orderedAscending
    }
    return (defId, result)
}

func resolveDevice(requestedUid: String?) -> (AudioObjectID, InputDeviceInfo)? {
    let (_, items) = listInputDevices()
    if let want = requestedUid, !want.isEmpty, want != "default" {
        if let found = items.first(where: { $0.1.uid == want }) {
            return found
        }
    }
    if let def = items.first(where: { $0.1.isDefault }) {
        return def
    }
    return items.first
}

func writeJsonAtomic<T: Encodable>(_ value: T, to path: String) {
    let encoder = JSONEncoder()
    guard let data = try? encoder.encode(value) else { return }
    let url = URL(fileURLWithPath: path)
    let tmp = URL(fileURLWithPath: path + ".tmp")
    do {
        try data.write(to: tmp, options: .atomic)
        if FileManager.default.fileExists(atPath: url.path) {
            _ = try? FileManager.default.replaceItemAt(url, withItemAt: tmp)
        } else {
            try FileManager.default.moveItem(at: tmp, to: url)
        }
    } catch {
        try? FileManager.default.removeItem(at: tmp)
    }
}

func printJson<T: Encodable>(_ value: T) {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    if let data = try? encoder.encode(value), let text = String(data: data, encoding: .utf8) {
        print(text)
    }
}

func requestMicPermissionIfNeeded(stillWanted: () -> Bool) -> AVAuthorizationStatus {
    let initial = AVCaptureDevice.authorizationStatus(for: .audio)
    if initial != .notDetermined {
        return initial
    }
    let sem = DispatchSemaphore(value: 0)
    AVCaptureDevice.requestAccess(for: .audio) { _ in sem.signal() }
    while sem.wait(timeout: .now() + 0.1) == .timedOut {
        if !stillWanted() {
            return AVCaptureDevice.authorizationStatus(for: .audio)
        }
    }
    return AVCaptureDevice.authorizationStatus(for: .audio)
}

func bindInputDevice(_ engine: AVAudioEngine, deviceId: AudioObjectID) -> OSStatus {
    guard let unit = engine.inputNode.audioUnit else { return -1 }
    var dev = deviceId
    return AudioUnitSetProperty(
        unit,
        kAudioOutputUnitProperty_CurrentDevice,
        kAudioUnitScope_Global,
        0,
        &dev,
        UInt32(MemoryLayout<AudioDeviceID>.size)
    )
}

func bufferLevels(_ buffer: AVAudioPCMBuffer) -> (rmsDb: Double, peakDb: Double) {
    let frames = Int(buffer.frameLength)
    guard frames > 0 else { return (-96.0, -96.0) }
    var sumSq: Double = 0
    var peak: Float = 0
    if let chData = buffer.floatChannelData {
        let channels = max(1, Int(buffer.format.channelCount))
        for c in 0..<channels {
            let ptr = chData[c]
            for i in 0..<frames {
                let s = abs(ptr[i])
                if s > peak { peak = s }
                sumSq += Double(s) * Double(s)
            }
        }
        let rms = sqrt(sumSq / Double(frames * channels))
        let rmsDb = rms > 1e-6 ? max(-96.0, 20.0 * log10(rms)) : -96.0
        let peakDb = peak > 1e-6 ? max(-96.0, 20.0 * log10(Double(peak))) : -96.0
        return ((rmsDb * 10.0).rounded() / 10.0, (peakDb * 10.0).rounded() / 10.0)
    }
    return (-96.0, -96.0)
}

func parseFlag(_ args: [String], _ flag: String) -> String? {
    guard let idx = args.firstIndex(of: flag), idx + 1 < args.count else { return nil }
    return args[idx + 1]
}

func runDevices() -> Int32 {
    let status = AVCaptureDevice.authorizationStatus(for: .audio)
    let (_, items) = listInputDevices()
    let defUid = items.first(where: { $0.1.isDefault })?.1.uid ?? ""
    printJson(DevicesReport(
        authorization: authString(status),
        defaultUid: defUid,
        clamshellClosed: isClamshellClosed(),
        devices: items.map { $0.1 }
    ))
    return 0
}

func runMeter(_ args: [String]) -> Int32 {
    guard let statusPath = parseFlag(args, "--status"),
          let stopPath = parseFlag(args, "--stop"),
          let ownerStr = parseFlag(args, "--owner"),
          let owner = Int32(ownerStr) else {
        fputs("usage: mac_mic meter --status <path.json> --stop <stop-file> --owner <pid> [--device <uid>]\n", stderr)
        return 2
    }
    let requestedUid = parseFlag(args, "--device")
    let deadline = ProcessInfo.processInfo.systemUptime + 3600

    func wanted() -> Bool {
        !FileManager.default.fileExists(atPath: stopPath) &&
            kill(owner, 0) == 0 &&
            ProcessInfo.processInfo.systemUptime < deadline
    }

    guard let (devId, devInfo) = resolveDevice(requestedUid: requestedUid) else {
        writeJsonAtomic(MeterSnapshot(
            authorization: authString(AVCaptureDevice.authorizationStatus(for: .audio)),
            state: "no-device",
            deviceUid: "",
            deviceName: "",
            rmsDb: -96.0,
            peakDb: -96.0,
            maxPeakDb: -96.0,
            recentPeakDb: -96.0,
            muted: false,
            volume: 0.0,
            transport: "",
            clamshellClosed: isClamshellClosed(),
            heardSignal: false,
            lastBufferMs: 0,
            error: "No audio input device found on this Mac.",
            updatedMs: nowMs()
        ), to: statusPath)
        return 1
    }

    let initialAuth = AVCaptureDevice.authorizationStatus(for: .audio)
    writeJsonAtomic(MeterSnapshot(
        authorization: authString(initialAuth),
        state: initialAuth == .notDetermined ? "not-determined" : "starting",
        deviceUid: devInfo.uid,
        deviceName: devInfo.name,
        rmsDb: -96.0,
        peakDb: -96.0,
        maxPeakDb: -96.0,
        recentPeakDb: -96.0,
        muted: devInfo.muted,
        volume: devInfo.volume,
        transport: devInfo.transport,
        clamshellClosed: isClamshellClosed(),
        heardSignal: false,
        lastBufferMs: 0,
        error: "",
        updatedMs: nowMs()
    ), to: statusPath)

    let auth = requestMicPermissionIfNeeded(stillWanted: wanted)
    guard auth == .authorized else {
        let stateName = auth == .notDetermined ? "not-determined" : "denied"
        let errText = auth == .notDetermined
            ? "Waiting for macOS Microphone permission prompt."
            : "Microphone access is blocked in macOS Privacy & Security -> Microphone."
        writeJsonAtomic(MeterSnapshot(
            authorization: authString(auth),
            state: stateName,
            deviceUid: devInfo.uid,
            deviceName: devInfo.name,
            rmsDb: -96.0,
            peakDb: -96.0,
            maxPeakDb: -96.0,
            recentPeakDb: -96.0,
            muted: devInfo.muted,
            volume: devInfo.volume,
            transport: devInfo.transport,
            clamshellClosed: isClamshellClosed(),
            heardSignal: false,
            lastBufferMs: 0,
            error: errText,
            updatedMs: nowMs()
        ), to: statusPath)
        return 3
    }

    let engine = AVAudioEngine()
    let bindErr = bindInputDevice(engine, deviceId: devId)
    if bindErr != noErr {
        fputs("mac_mic: bindInputDevice status \(bindErr), continuing with default\n", stderr)
    }

    let input = engine.inputNode
    let hwFormat = input.inputFormat(forBus: 0)
    guard hwFormat.channelCount > 0 && hwFormat.sampleRate > 0 else {
        writeJsonAtomic(MeterSnapshot(
            authorization: authString(auth),
            state: "error",
            deviceUid: devInfo.uid,
            deviceName: devInfo.name,
            rmsDb: -96.0,
            peakDb: -96.0,
            maxPeakDb: -96.0,
            recentPeakDb: -96.0,
            muted: deviceMuted(devId),
            volume: deviceVolume(devId),
            transport: devInfo.transport,
            clamshellClosed: isClamshellClosed(),
            heardSignal: false,
            lastBufferMs: 0,
            error: "Input device returned an empty audio format (0 channels).",
            updatedMs: nowMs()
        ), to: statusPath)
        return 4
    }

    let lock = NSLock()
    var latestRms: Double = -96.0
    var latestPeak: Double = -96.0
    var maxPeak: Double = -96.0
    var recentWindow: [(Double, Double)] = []
    var heard = false
    var lastBufMs: Int64 = 0

    input.installTap(onBus: 0, bufferSize: 1024, format: hwFormat) { buffer, _ in
        let (r, p) = bufferLevels(buffer)
        let t = ProcessInfo.processInfo.systemUptime
        let ts = nowMs()
        lock.lock()
        latestRms = r
        latestPeak = p
        lastBufMs = ts
        if p > maxPeak { maxPeak = p }
        if p > -45.0 { heard = true }
        recentWindow.append((t, p))
        recentWindow.removeAll { t - $0.0 > 3.0 }
        lock.unlock()
    }

    do {
        engine.prepare()
        try engine.start()
    } catch {
        writeJsonAtomic(MeterSnapshot(
            authorization: authString(auth),
            state: "error",
            deviceUid: devInfo.uid,
            deviceName: devInfo.name,
            rmsDb: -96.0,
            peakDb: -96.0,
            maxPeakDb: -96.0,
            recentPeakDb: -96.0,
            muted: deviceMuted(devId),
            volume: deviceVolume(devId),
            transport: devInfo.transport,
            clamshellClosed: isClamshellClosed(),
            heardSignal: false,
            lastBufferMs: 0,
            error: "Failed to start audio engine: \(error.localizedDescription)",
            updatedMs: nowMs()
        ), to: statusPath)
        return 4
    }

    while wanted() {
        let nowUp = ProcessInfo.processInfo.systemUptime
        lock.lock()
        recentWindow.removeAll { nowUp - $0.0 > 3.0 }
        let r = latestRms
        let p = latestPeak
        let mx = maxPeak
        let rec = recentWindow.map { $0.1 }.max() ?? -96.0
        let h = heard
        let lbm = lastBufMs
        lock.unlock()

        writeJsonAtomic(MeterSnapshot(
            authorization: authString(auth),
            state: "live",
            deviceUid: devInfo.uid,
            deviceName: devInfo.name,
            rmsDb: r,
            peakDb: p,
            maxPeakDb: mx,
            recentPeakDb: rec,
            muted: deviceMuted(devId),
            volume: (deviceVolume(devId) * 100.0).rounded() / 100.0,
            transport: devInfo.transport,
            clamshellClosed: isClamshellClosed(),
            heardSignal: h,
            lastBufferMs: lbm,
            error: "",
            updatedMs: nowMs()
        ), to: statusPath)
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
    }

    input.removeTap(onBus: 0)
    engine.stop()
    return 0
}

func mixToMonoFloat(_ buffer: AVAudioPCMBuffer, monoFormat: AVAudioFormat) -> AVAudioPCMBuffer? {
    let frames = Int(buffer.frameLength)
    guard frames > 0,
          let mono = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: buffer.frameLength),
          let dst = mono.floatChannelData?[0] else {
        return nil
    }
    mono.frameLength = buffer.frameLength
    let channels = max(1, Int(buffer.format.channelCount))
    if let chData = buffer.floatChannelData {
        // Count active channels in this buffer so a single mic on input 2..8 of a multi-channel
        // interface keeps full 0 dB gain while dual-mono / stereo mics average cleanly without clipping.
        var active = 0
        for c in 0..<channels {
            let ptr = chData[c]
            var chPeak: Float = 0
            for i in 0..<frames {
                let v = abs(ptr[i])
                if v > chPeak { chPeak = v }
            }
            if chPeak > 1e-5 { active += 1 }
        }
        let scale: Float = active > 0 ? (1.0 / Float(active)) : 0.0
        for i in 0..<frames {
            var sum: Float = 0
            for c in 0..<channels {
                sum += chData[c][i]
            }
            dst[i] = max(-1.0, min(1.0, sum * scale))
        }
        return mono
    }
    if let int16Data = buffer.int16ChannelData {
        let scale: Float = 1.0 / (32768.0 * Float(channels))
        for i in 0..<frames {
            var sum: Float = 0
            for c in 0..<channels {
                sum += Float(int16Data[c][i])
            }
            dst[i] = max(-1.0, min(1.0, sum * scale))
        }
        return mono
    }
    for i in 0..<frames { dst[i] = 0 }
    return mono
}

func int16BufferLevels(_ buffer: AVAudioPCMBuffer) -> (rmsDb: Double, peakDb: Double) {
    let frames = Int(buffer.frameLength)
    guard frames > 0, let ptr = buffer.int16ChannelData?[0] else { return (-96.0, -96.0) }
    var sumSq: Double = 0
    var peak: Int32 = 0
    for i in 0..<frames {
        let s = abs(Int32(ptr[i]))
        if s > peak { peak = s }
        let norm = Double(ptr[i]) / 32768.0
        sumSq += norm * norm
    }
    let rms = sqrt(sumSq / Double(frames))
    let pk = Double(peak) / 32768.0
    let rmsDb = rms > 1e-6 ? max(-96.0, 20.0 * log10(rms)) : -96.0
    let peakDb = pk > 1e-6 ? max(-96.0, 20.0 * log10(pk)) : -96.0
    return ((rmsDb * 10.0).rounded() / 10.0, (peakDb * 10.0).rounded() / 10.0)
}

func startMonoWavCapture(
    outWavUrl: URL,
    deviceId: AudioObjectID,
    onFirstBuffer: @escaping (Int64) -> Void,
    onLevels: @escaping (Double, Double) -> Void
) throws -> (AVAudioEngine, () -> Void, Bool) {
    let engine = AVAudioEngine()
    let bindErr = bindInputDevice(engine, deviceId: deviceId)
    let boundRequested = (bindErr == noErr)
    if !boundRequested {
        fputs("mac_mic: bindInputDevice status \(bindErr), using system default input\n", stderr)
    }
    let input = engine.inputNode
    let hwFormat = input.inputFormat(forBus: 0)
    guard hwFormat.channelCount > 0 && hwFormat.sampleRate > 0 else {
        throw NSError(domain: "mac_mic", code: 4, userInfo: [NSLocalizedDescriptionKey: "Input device has no active channels."])
    }
    guard let monoFormat = AVAudioFormat(standardFormatWithSampleRate: hwFormat.sampleRate, channels: 1) else {
        throw NSError(domain: "mac_mic", code: 5, userInfo: [NSLocalizedDescriptionKey: "Cannot create mono float format."])
    }
    guard let outFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true) else {
        throw NSError(domain: "mac_mic", code: 5, userInfo: [NSLocalizedDescriptionKey: "Cannot create 16kHz PCM format."])
    }
    // Downmix N-channel hardware buffers to 1-ch Float32 manually before resampling, because
    // AVAudioConverter silently outputs all zeros for 3+ channel DiscreteInOrder layouts.
    guard let converter = AVAudioConverter(from: monoFormat, to: outFormat) else {
        throw NSError(domain: "mac_mic", code: 6, userInfo: [NSLocalizedDescriptionKey: "Cannot create audio converter."])
    }

    try? FileManager.default.removeItem(at: outWavUrl)
    var outFile: AVAudioFile? = try AVAudioFile(forWriting: outWavUrl, settings: outFormat.settings, commonFormat: .pcmFormatInt16, interleaved: true)
    let writeLock = NSLock()
    var firstSeen = false
    var stopped = false

    input.installTap(onBus: 0, bufferSize: 2048, format: hwFormat) { buffer, when in
        guard let monoBuf = mixToMonoFloat(buffer, monoFormat: monoFormat) else { return }

        let ratio = outFormat.sampleRate / monoFormat.sampleRate
        let outCap = AVAudioFrameCount(max(64.0, ceil(Double(monoBuf.frameLength) * ratio) + 64.0))
        guard let converted = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: outCap) else { return }

        var consumed = false
        var convErr: NSError?
        let status = converter.convert(to: converted, error: &convErr) { _, outStatus in
            if consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return monoBuf
        }
        guard status != .error, convErr == nil, converted.frameLength > 0 else { return }

        // Measure levels from the actual converted PCM written to disk so silent conversion
        // can never hide behind a green meter.
        let (r, p) = int16BufferLevels(converted)
        onLevels(r, p)

        // Stamp first-sample capture time rather than callback arrival time so the mic
        // track does not lag the video by one tap buffer (43-128 ms).
        let bufDurSec = Double(buffer.frameLength) / hwFormat.sampleRate
        var ageSec = bufDurSec
        if when.isHostTimeValid {
            let delta = AVAudioTime.seconds(forHostTime: mach_absolute_time()) - AVAudioTime.seconds(forHostTime: when.hostTime)
            if delta >= bufDurSec * 0.5 && delta <= 1.0 {
                ageSec = delta
            }
        }
        let firstSampleUnixMs = nowMs() - Int64((ageSec * 1000.0).rounded())

        writeLock.lock()
        if !stopped, let file = outFile {
            if !firstSeen {
                firstSeen = true
                onFirstBuffer(firstSampleUnixMs)
            }
            try? file.write(from: converted)
        }
        writeLock.unlock()
    }

    engine.prepare()
    try engine.start()

    let stopFn = {
        input.removeTap(onBus: 0)
        engine.stop()
        writeLock.lock()
        stopped = true
        outFile = nil
        writeLock.unlock()
    }
    return (engine, stopFn, boundRequested)
}

func runSelfTestDownmix() -> Int32 {
    guard let monoFormat = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1),
          let outFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true),
          let converter = AVAudioConverter(from: monoFormat, to: outFormat) else {
        fputs("self-test: failed to build formats\n", stderr)
        return 1
    }
    var results: [String: Double] = [:]
    for (channels, hotChannel) in [(1, 0), (2, 1), (4, 2), (8, 6)] {
        let layout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | UInt32(channels))!
        let hwFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000, interleaved: false, channelLayout: layout)
        let buf = AVAudioPCMBuffer(pcmFormat: hwFmt, frameCapacity: 2048)!
        buf.frameLength = 2048
        for c in 0..<channels {
            let ptr = buf.floatChannelData![c]
            for i in 0..<2048 {
                ptr[i] = (c == hotChannel) ? Float(0.5 * sin(2.0 * Double.pi * 440.0 * Double(i) / 48000.0)) : 0.0
            }
        }
        guard let mono = mixToMonoFloat(buf, monoFormat: monoFormat) else { return 2 }
        converter.reset()
        let outBuf = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: 1024)!
        var consumed = false
        var err: NSError?
        let st = converter.convert(to: outBuf, error: &err) { _, status in
            if consumed { status.pointee = .noDataNow; return nil }
            consumed = true; status.pointee = .haveData; return mono
        }
        guard st != .error, err == nil, outBuf.frameLength > 0 else { return 3 }
        let (_, pk) = int16BufferLevels(outBuf)
        results["\(channels)ch_hot\(hotChannel)"] = pk
        if pk < -10.0 {
            fputs("self-test failed for \(channels)ch hot \(hotChannel): peak=\(pk) dB\n", stderr)
            return 4
        }
    }
    printJson(results)
    return 0
}

func runTest(_ args: [String]) -> Int32 {
    guard let outPath = parseFlag(args, "--out") else {
        fputs("usage: mac_mic test --out <path.wav> [--device <uid>] [--seconds 2.0]\n", stderr)
        return 2
    }
    let requestedUid = parseFlag(args, "--device")
    let seconds = max(0.5, min(10.0, Double(parseFlag(args, "--seconds") ?? "2.0") ?? 2.0))
    let authDeadline = ProcessInfo.processInfo.systemUptime + 12.0
    let auth = requestMicPermissionIfNeeded(stillWanted: { ProcessInfo.processInfo.systemUptime < authDeadline })
    guard let (devId, devInfo) = resolveDevice(requestedUid: requestedUid) else {
        printJson(TestResult(ok: false, authorization: authString(auth), deviceUid: "", deviceName: "", path: outPath, seconds: 0, peakDb: -96, rmsDb: -96, muted: false, volume: 0, clamshellClosed: isClamshellClosed(), error: "No input device found."))
        return 1
    }
    guard auth == .authorized else {
        printJson(TestResult(ok: false, authorization: authString(auth), deviceUid: devInfo.uid, deviceName: devInfo.name, path: outPath, seconds: 0, peakDb: -96, rmsDb: -96, muted: devInfo.muted, volume: devInfo.volume, clamshellClosed: isClamshellClosed(), error: "Microphone access denied or timed out."))
        return 3
    }

    let lock = NSLock()
    var maxPeak: Double = -96.0
    var maxRms: Double = -96.0
    do {
        let (_, stopFn, boundOk) = try startMonoWavCapture(
            outWavUrl: URL(fileURLWithPath: outPath),
            deviceId: devId,
            onFirstBuffer: { _ in },
            onLevels: { r, p in
                lock.lock()
                if p > maxPeak { maxPeak = p }
                if r > maxRms { maxRms = r }
                lock.unlock()
            }
        )
        let activeInfo = (!boundOk ? resolveDevice(requestedUid: nil)?.1 : nil) ?? devInfo
        let endAt = ProcessInfo.processInfo.systemUptime + seconds
        while ProcessInfo.processInfo.systemUptime < endAt {
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.025))
        }
        stopFn()
        printJson(TestResult(
            ok: true,
            authorization: authString(auth),
            deviceUid: activeInfo.uid,
            deviceName: activeInfo.name,
            path: outPath,
            seconds: seconds,
            peakDb: maxPeak,
            rmsDb: maxRms,
            muted: deviceMuted(devId),
            volume: (deviceVolume(devId) * 100.0).rounded() / 100.0,
            clamshellClosed: isClamshellClosed(),
            error: ""
        ))
        return 0
    } catch {
        printJson(TestResult(ok: false, authorization: authString(auth), deviceUid: devInfo.uid, deviceName: devInfo.name, path: outPath, seconds: 0, peakDb: -96, rmsDb: -96, muted: deviceMuted(devId), volume: deviceVolume(devId), clamshellClosed: isClamshellClosed(), error: error.localizedDescription))
        return 4
    }
}

func runRecord(_ args: [String]) -> Int32 {
    guard let dirPath = parseFlag(args, "--dir"),
          let ownerStr = parseFlag(args, "--owner"),
          let owner = Int32(ownerStr) else {
        fputs("usage: mac_mic record --dir <session-dir> --owner <pid> [--device <uid>]\n", stderr)
        return 2
    }
    let requestedUid = parseFlag(args, "--device")
    let folder = URL(fileURLWithPath: dirPath, isDirectory: true)
    let pending = folder.appendingPathComponent("pending")
    let ready = folder.appendingPathComponent("voice-start")
    let livePath = folder.appendingPathComponent("mic-live.json").path
    let waveUrl = folder.appendingPathComponent("voice.wav")
    let deadline = ProcessInfo.processInfo.systemUptime + 3700

    func wanted() -> Bool {
        FileManager.default.fileExists(atPath: pending.path) &&
            kill(owner, 0) == 0 &&
            ProcessInfo.processInfo.systemUptime < deadline
    }

    guard wanted() else { return 2 }
    let auth = requestMicPermissionIfNeeded(stillWanted: wanted)
    guard auth == .authorized else { return 3 }
    guard wanted() else { return 2 }
    guard let (devId, devInfo) = resolveDevice(requestedUid: requestedUid) else { return 4 }

    let lock = NSLock()
    var latestRms: Double = -96.0
    var latestPeak: Double = -96.0
    var maxPeak: Double = -96.0
    var recentWindow: [(Double, Double)] = []
    var heard = false
    var readyWritten = false
    var lastBufMs: Int64 = 0

    do {
        let (_, stopFn, boundOk) = try startMonoWavCapture(
            outWavUrl: waveUrl,
            deviceId: devId,
            onFirstBuffer: { firstSampleMs in
                if !readyWritten {
                    readyWritten = true
                    try? String(firstSampleMs).write(to: ready, atomically: true, encoding: .utf8)
                }
            },
            onLevels: { r, p in
                let t = ProcessInfo.processInfo.systemUptime
                let ts = nowMs()
                lock.lock()
                latestRms = r
                latestPeak = p
                lastBufMs = ts
                if p > maxPeak { maxPeak = p }
                if p > -45.0 { heard = true }
                recentWindow.append((t, p))
                recentWindow.removeAll { t - $0.0 > 4.0 }
                lock.unlock()
            }
        )
        let activeInfo = (!boundOk ? resolveDevice(requestedUid: nil)?.1 : nil) ?? devInfo
        let activeId = (!boundOk ? resolveDevice(requestedUid: nil)?.0 : nil) ?? devId

        var lastLiveWrite: Double = 0
        while wanted() {
            let nowUptime = ProcessInfo.processInfo.systemUptime
            if nowUptime - lastLiveWrite >= 0.4 {
                lastLiveWrite = nowUptime
                lock.lock()
                recentWindow.removeAll { nowUptime - $0.0 > 4.0 }
                let r = latestRms
                let p = latestPeak
                let mx = maxPeak
                let rec = recentWindow.map { $0.1 }.max() ?? -96.0
                let h = heard
                let lbm = lastBufMs
                lock.unlock()
                writeJsonAtomic(MeterSnapshot(
                    authorization: authString(auth),
                    state: "recording",
                    deviceUid: activeInfo.uid,
                    deviceName: activeInfo.name,
                    rmsDb: r,
                    peakDb: p,
                    maxPeakDb: mx,
                    recentPeakDb: rec,
                    muted: deviceMuted(activeId),
                    volume: (deviceVolume(activeId) * 100.0).rounded() / 100.0,
                    transport: activeInfo.transport,
                    clamshellClosed: isClamshellClosed(),
                    heardSignal: h,
                    lastBufferMs: lbm,
                    error: "",
                    updatedMs: nowMs()
                ), to: livePath)
            }
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.025))
        }
        stopFn()
        return 0
    } catch {
        fputs("mac_mic record failed: \(error.localizedDescription)\n", stderr)
        return 4
    }
}

let allArgs = Array(CommandLine.arguments.dropFirst())
guard let cmd = allArgs.first else {
    fputs("usage: mac_mic devices|meter|test|record ...\n", stderr)
    exit(2)
}
switch cmd {
case "devices": exit(runDevices())
case "meter": exit(runMeter(Array(allArgs.dropFirst())))
case "test": exit(runTest(Array(allArgs.dropFirst())))
case "record": exit(runRecord(Array(allArgs.dropFirst())))
case "self-test-downmix": exit(runSelfTestDownmix())
default:
    fputs("unknown command: \(cmd)\n", stderr)
    exit(2)
}
