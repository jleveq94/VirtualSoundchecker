import Darwin
import Foundation

enum Paths {
    static let support: URL = {
        if let p = ProcessInfo.processInfo.environment["VSC_SUPPORT_DIR"] { return URL(fileURLWithPath: p) }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Virtual Soundcheck")
    }()
}

enum SingleInstance {
    private static var descriptor: Int32 = -1
    /// The lock belongs to the process, so it disappears with it, however it ends.
    static func acquire() -> Bool {
        try? FileManager.default.createDirectory(at: Paths.support, withIntermediateDirectories: true)
        descriptor = open(Paths.support.appendingPathComponent("instance.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o644)
        guard descriptor >= 0 else { return true }      // never refuse to start over a lock file
        for _ in 0..<20 {
            if flock(descriptor, LOCK_EX | LOCK_NB) == 0 { return true }
            usleep(100_000)
        }
        return false
    }
}

/// A second, tiny process that waits for the app to exit. If a recording was in progress it opens
/// the app again, which repairs the files and carries on recording.
enum Watchdog {
    static func launch() {
        guard Bundle.main.bundleIdentifier != nil, let exe = Bundle.main.executableURL else { return }
        let p = Process()
        p.executableURL = exe
        p.arguments = ["--watchdog", "\(getpid())", Paths.support.path, Bundle.main.bundlePath]
        try? p.run()
    }

    static func run(pid: pid_t, support: URL, bundle: String) -> Never {
        setsid()
        signal(SIGHUP, SIG_IGN)
        let queue = kqueue()
        var e = kevent(ident: UInt(pid), filter: Int16(EVFILT_PROC), flags: UInt16(EV_ADD | EV_ONESHOT), fflags: UInt32(NOTE_EXIT), data: 0, udata: nil)
        // Registration fails when the app is already gone, which is just as good as being told.
        if kevent(queue, &e, 1, nil, 0, nil) == 0 {
            var out = kevent()
            while kevent(queue, nil, 0, &out, 1, nil) < 0 && errno == EINTR {}
        }
        // Removed whenever a recording ends normally, so its presence means it did not.
        guard FileManager.default.fileExists(atPath: support.appendingPathComponent("active-recording.json").path) else { exit(0) }

        let history = support.appendingPathComponent("relaunches.json")
        let now = Date().timeIntervalSince1970
        var times = ((try? Data(contentsOf: history)).flatMap { try? JSONDecoder().decode([Double].self, from: $0) } ?? []).filter { now - $0 < 300 }
        if times.count >= 3 { sleep(60) }               // crashing repeatedly: slow down, never give up
        times.append(now)
        try? JSONEncoder().encode(times).write(to: history)

        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        let env = ProcessInfo.processInfo.environment.filter { $0.key.hasPrefix("VSC_") }.flatMap { ["--env", "\($0.key)=\($0.value)"] }
        p.arguments = ["-n"] + env + [bundle]
        try? p.run()
        p.waitUntilExit()
        exit(0)
    }
}
