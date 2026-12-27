#if os(macOS)
import AudioToolbox
import CEngine
import CoreAudio
import Foundation

/// Talks to the HAL directly: every channel of the device, in its native clock, with a plain C
/// callback and nothing in between.
public final class CoreAudioBackend: AudioBackend, @unchecked Sendable {
    private struct Running { var device: AudioObjectID; var proc: AudioDeviceIOProcID }
    private var input: Running?
    private var output: Running?
    private let listenerQueue = DispatchQueue(label: "vsc.hal.listener")
    private let onChange: @Sendable () -> Void
    public var bufferFrames = AppConfig.defaultBuffer

    public init(onChange: @escaping @Sendable () -> Void) {
        self.onChange = onChange
        for sel in [kAudioHardwarePropertyDevices, kAudioHardwarePropertyServiceRestarted] {
            var a = Self.address(sel)
            AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &a, listenerQueue) { _, _ in onChange() }
        }
    }

    // MARK: Property helpers

    private static func address(_ s: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                                _ element: UInt32 = kAudioObjectPropertyElementMain) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: s, mScope: scope, mElement: element)
    }

    private static func get<T>(_ id: AudioObjectID, _ a: AudioObjectPropertyAddress, _ initial: T) -> T? {
        var a = a, v = initial, size = UInt32(MemoryLayout<T>.size)
        return withUnsafeMutablePointer(to: &v) { AudioObjectGetPropertyData(id, &a, 0, nil, &size, $0) } == noErr ? v : nil
    }

    private static func string(_ id: AudioObjectID, _ a: AudioObjectPropertyAddress) -> String? {
        var a = a
        guard AudioObjectHasProperty(id, &a) else { return nil }
        var s: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, &s) == noErr, let s else { return nil }
        return s.takeRetainedValue() as String
    }

    private static func ids(_ object: AudioObjectID, _ a: AudioObjectPropertyAddress) -> [AudioObjectID] {
        var a = a, size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &a, 0, nil, &size) == noErr, size > 0 else { return [] }
        var out = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(object, &a, 0, nil, &size, &out) == noErr else { return [] }
        return Array(out.prefix(Int(size) / MemoryLayout<AudioObjectID>.size))
    }

    private static func channelCount(_ id: AudioObjectID, _ scope: AudioObjectPropertyScope) -> Int {
        var a = address(kAudioDevicePropertyStreamConfiguration, scope), size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &a, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, raw) == noErr else { return 0 }
        return UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self)).reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private static func rate(_ id: AudioObjectID) -> Double? { get(id, address(kAudioDevicePropertyNominalSampleRate), Float64(0)) }

    private static func find(_ uid: String) -> AudioObjectID? {
        ids(AudioObjectID(kAudioObjectSystemObject), address(kAudioHardwarePropertyDevices))
            .first { string($0, address(kAudioDevicePropertyDeviceUID)) == uid }
    }

    // MARK: AudioBackend

    public func devices() -> [AudioDevice] {
        Self.ids(AudioObjectID(kAudioObjectSystemObject), Self.address(kAudioHardwarePropertyDevices)).compactMap { id in
            guard let uid = Self.string(id, Self.address(kAudioDevicePropertyDeviceUID)) else { return nil }
            let ins = Self.channelCount(id, kAudioObjectPropertyScopeInput), outs = Self.channelCount(id, kAudioObjectPropertyScopeOutput)
            guard ins + outs > 0 else { return nil }
            func names(_ n: Int, _ scope: AudioObjectPropertyScope) -> [String] {
                (0..<n).map { Self.string(id, Self.address(kAudioObjectPropertyElementName, scope, UInt32($0 + 1))) ?? "" }
            }
            return AudioDevice(uid: uid, name: Self.string(id, Self.address(kAudioObjectPropertyName)) ?? uid, inputs: ins, outputs: outs,
                               sampleRate: Self.rate(id) ?? 0, inputNames: names(ins, kAudioObjectPropertyScopeInput),
                               outputNames: names(outs, kAudioObjectPropertyScopeOutput))
        }
    }

    /// Asks for a rate and waits briefly: hardware changes asynchronously, or not at all when clocked externally.
    private func setRate(_ id: AudioObjectID, _ want: Double) -> Double {
        guard let now = Self.rate(id), now != want else { return Self.rate(id) ?? 0 }
        var a = Self.address(kAudioDevicePropertyNominalSampleRate), v = Float64(want)
        guard AudioObjectSetPropertyData(id, &a, 0, nil, UInt32(MemoryLayout<Float64>.size), &v) == noErr else { return now }
        for _ in 0..<20 { if Self.rate(id) == want { return want }; usleep(50_000) }
        return Self.rate(id) ?? now
    }

    private func checkFormat(_ id: AudioObjectID, _ scope: AudioObjectPropertyScope) throws {
        for s in Self.ids(id, Self.address(kAudioDevicePropertyStreams, scope)) {
            guard let f = Self.get(s, Self.address(kAudioStreamPropertyVirtualFormat), AudioStreamBasicDescription()) else { continue }
            guard f.mFormatID == kAudioFormatLinearPCM, f.mFormatFlags & kAudioFormatFlagIsFloat != 0, f.mBitsPerChannel == 32 else {
                throw EngineError("The device uses an audio format this app cannot read.")
            }
        }
    }

    private func setBufferSize(_ id: AudioObjectID) {
        var frames = UInt32(bufferFrames)
        if let r = Self.get(id, Self.address(kAudioDevicePropertyBufferFrameSizeRange), AudioValueRange()) {
            frames = UInt32(min(max(Double(frames), r.mMinimum), r.mMaximum))
        }
        var a = Self.address(kAudioDevicePropertyBufferFrameSize)
        AudioObjectSetPropertyData(id, &a, 0, nil, UInt32(MemoryLayout<UInt32>.size), &frames)
    }

    private func run(_ id: AudioObjectID, _ proc: @escaping AudioDeviceIOProc, _ client: OpaquePointer) throws -> Running {
        var p: AudioDeviceIOProcID?
        var e = AudioDeviceCreateIOProcID(id, proc, UnsafeMutableRawPointer(client), &p)
        guard e == noErr, let p else { throw EngineError("The device could not be opened (error \(e)).") }
        e = AudioDeviceStart(id, p)
        guard e == noErr else {
            AudioDeviceDestroyIOProcID(id, p)
            throw EngineError("The device could not be started (error \(e)).")
        }
        return Running(device: id, proc: p)
    }

    private func halt(_ r: Running?) {
        guard let r else { return }
        AudioDeviceStop(r.device, r.proc)
        AudioDeviceDestroyIOProcID(r.device, r.proc)
    }

    public func startInput(uid: String, sampleRate: Double?, capture: OpaquePointer) throws -> Double {
        stopInput()
        guard let id = Self.find(uid) else { throw EngineError("The audio device is not connected.") }
        guard Self.channelCount(id, kAudioObjectPropertyScopeInput) > 0 else { throw EngineError("The audio device has no inputs.") }
        let rate = sampleRate.map { setRate(id, $0) } ?? Self.rate(id) ?? 0
        guard rate > 0 else { throw EngineError("The audio device reports no sample rate.") }
        try checkFormat(id, kAudioObjectPropertyScopeInput)
        setBufferSize(id)
        vsc_capture_mark_restart(capture, rate)
        input = try run(id, vsc_capture_ioproc, capture)
        return rate
    }

    public func stopInput() { halt(input); input = nil }

    public func inputRate() -> Double? {
        guard let r = input, let alive = Self.get(r.device, Self.address(kAudioDevicePropertyDeviceIsAlive), UInt32(0)), alive != 0 else { return nil }
        return Self.rate(r.device)
    }

    public func inputBuffer() -> Int? {
        input.flatMap { Self.get($0.device, Self.address(kAudioDevicePropertyBufferFrameSize), UInt32(0)) }.map(Int.init)
    }

    public func startOutput(uid: String, sampleRate: Double, player: OpaquePointer) throws {
        stopOutput()
        guard let id = Self.find(uid) else { throw EngineError("The playback device is not connected.") }
        guard Self.channelCount(id, kAudioObjectPropertyScopeOutput) > 0 else { throw EngineError("The playback device has no outputs.") }
        let got = setRate(id, sampleRate)
        guard got == sampleRate else { throw EngineError("This recording is \(Int(sampleRate)) Hz but the device is locked to \(Int(got)) Hz. Change the sample rate on the console, or in Dante Controller for Dante Virtual Soundcard.") }
        try checkFormat(id, kAudioObjectPropertyScopeOutput)
        setBufferSize(id)
        output = try run(id, vsc_player_ioproc, player)
    }

    public func stopOutput() { halt(output); output = nil }

    deinit { stopInput(); stopOutput() }
}
#endif
