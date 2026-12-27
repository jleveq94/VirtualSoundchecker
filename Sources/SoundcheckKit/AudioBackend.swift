import CEngine
import Foundation

public struct AudioDevice: Identifiable, Equatable, Sendable {
    public var uid: String
    public var name: String
    public var inputs: Int
    public var outputs: Int
    public var sampleRate: Double
    public var inputNames: [String]
    public var outputNames: [String]
    public var id: String { uid }
}

/// Everything the engine needs from audio hardware. All calls arrive on the engine queue.
public protocol AudioBackend: AnyObject {
    /// The buffer size to ask for the next time input or output starts.
    var bufferFrames: Int { get set }
    /// The buffer size the running input device settled on, which can differ from what was asked.
    func inputBuffer() -> Int?
    func devices() -> [AudioDevice]
    /// Starts delivering input to `capture`. Returns the rate the device actually runs at.
    func startInput(uid: String, sampleRate: Double?, capture: OpaquePointer) throws -> Double
    func stopInput()
    /// The running input device's current rate, or nil when it is stopped or gone.
    func inputRate() -> Double?
    func startOutput(uid: String, sampleRate: Double, player: OpaquePointer) throws
    /// After this returns the player is no longer in use.
    func stopOutput()
}

/// A console made of tone generators, for trying the app without hardware and for tests.
public final class SimulatedBackend: AudioBackend, @unchecked Sendable {
    public static let uid = "demo-console"
    private let lock = NSLock()
    private var present = true
    private var frozen = false
    private var silent = false
    private var rate: Double
    private let channels: Int
    private var input: Runner?
    private var output: Runner?

    public var bufferFrames = AppConfig.defaultBuffer
    private var inputFrames = 0
    public func inputBuffer() -> Int? { input == nil ? nil : inputFrames }

    private final class Runner: @unchecked Sendable {
        private let done = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var stopped = false
        init(rate: Double, frames: Int, body: @escaping (_ frame: UInt64, _ ns: UInt64) -> Void) {
            let t = Thread { [self] in
                let start = vsc_now_ns()
                var frame: UInt64 = 0
                while !isStopped {
                    let due = start + UInt64(Double(frame) * 1e9 / rate)
                    let now = vsc_now_ns()
                    if due > now { usleep(UInt32((due - now) / 1000)) }
                    body(frame, due)
                    frame += UInt64(frames)
                }
                done.signal()
            }
            t.qualityOfService = .userInteractive
            t.start()
        }
        private var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return stopped }
        func stop() { lock.lock(); stopped = true; lock.unlock(); done.wait() }
    }

    public init(channels: Int = 32, rate: Double = 48000) { self.channels = channels; self.rate = rate }

    private func locked<T>(_ f: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return f() }
    /// Simulates pulling / replugging the USB cable.
    public func setPresent(_ p: Bool) { locked { present = p } }
    /// Simulates a driver that stays listed but stops calling back.
    public func setFrozen(_ f: Bool) { locked { frozen = f } }
    /// Simulates a device that runs with nothing routed to it.
    public func setSilent(_ s: Bool) { locked { silent = s } }
    public func setRate(_ r: Double) { locked { rate = r } }

    public func devices() -> [AudioDevice] {
        locked {
            guard present else { return [] }
            return [AudioDevice(uid: Self.uid, name: "Demo Console", inputs: channels, outputs: channels, sampleRate: rate,
                                inputNames: Array(repeating: "", count: channels), outputNames: Array(repeating: "", count: channels))]
        }
    }

    public func startInput(uid: String, sampleRate: Double?, capture: OpaquePointer) throws -> Double {
        stopInput()
        guard uid == Self.uid, locked({ present }) else { throw EngineError("The audio device is not connected.") }
        let rate = locked { self.rate }
        vsc_capture_mark_restart(capture, rate)
        let n = channels, size = bufferFrames
        let buffer = UnsafeMutablePointer<Float>.allocate(capacity: size * n)
        let views = (0..<n).map { vsc_in_view(data: UnsafePointer(buffer + $0), stride: UInt32(n)) }
        inputFrames = size
        input = Runner(rate: rate, frames: size) { [weak self] frame, ns in
            guard let self, self.locked({ self.present && !self.frozen }) else { return }
            let quiet = self.locked { self.silent }
            for c in 0..<n {
                let step = 2 * Float.pi * (110 + 20 * Float(c)) / Float(rate)
                let swell = 0.5 + 0.5 * sinf(Float(Double(frame) / rate) * (0.7 + 0.13 * Float(c)) + Float(c))
                let level = quiet ? 0 : 0.6 * swell * swell
                for i in 0..<size {
                    buffer[i * n + c] = level * sinf(step * Float((frame + UInt64(i)) % UInt64(rate)))
                }
            }
            vsc_capture_process(capture, views, UInt32(n), UInt32(size), ns, Double(frame), true)
        }
        return rate
    }

    public func stopInput() { input?.stop(); input = nil }
    public func inputRate() -> Double? { locked { present && input != nil ? rate : nil } }

    public func startOutput(uid: String, sampleRate: Double, player: OpaquePointer) throws {
        stopOutput()
        guard uid == Self.uid, locked({ present }) else { throw EngineError("The audio device is not connected.") }
        guard locked({ rate }) == sampleRate else { throw EngineError("The device cannot run at \(Int(sampleRate)) Hz.") }
        let n = channels, size = bufferFrames
        let buffer = UnsafeMutablePointer<Float>.allocate(capacity: size * n)
        let views = (0..<n).map { vsc_out_view(data: buffer + $0, stride: UInt32(n)) }
        output = Runner(rate: sampleRate, frames: size) { [weak self] _, _ in
            guard let self, self.locked({ self.present }) else { return }
            buffer.update(repeating: 0, count: size * n)
            vsc_player_process(player, views, UInt32(n), UInt32(size))
        }
    }

    public func stopOutput() { output?.stop(); output = nil }
}
