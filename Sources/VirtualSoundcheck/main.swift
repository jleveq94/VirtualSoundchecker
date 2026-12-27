import AppKit
import SoundcheckKit

let arguments = CommandLine.arguments
if arguments.count == 5, arguments[1] == "--watchdog", let pid = pid_t(arguments[2]) {
    Watchdog.run(pid: pid, support: URL(fileURLWithPath: arguments[3]), bundle: arguments[4])
}
guard SingleInstance.acquire() else {
    // Two copies must never manage the same recordings: bring the first one forward instead.
    if let id = Bundle.main.bundleIdentifier {
        NSRunningApplication.runningApplications(withBundleIdentifier: id)
            .first { $0 != .current }?.activate(options: [.activateAllWindows])
    }
    exit(0)
}
SoundcheckApp.main()
