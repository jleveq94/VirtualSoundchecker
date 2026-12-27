import AppKit
import SwiftUI

struct SoundcheckApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var model = AppModel.shared

    var body: some Scene {
        Window("Virtual Soundcheck", id: "main") {
            RootView().environmentObject(model)
                .frame(minWidth: 920, minHeight: 600)
                .preferredColorScheme(.dark)
        }
        .defaultSize(width: 1080, height: 740)
        .commands {
            CommandMenu("Control") {
                Button("Start Recording") { model.record() }.keyboardShortcut("r").disabled(model.isRecording)
                Button("Stop Recording…") { model.confirmStop() }.keyboardShortcut(".").disabled(!model.isRecording)
                Button("Add Marker") { model.marker() }.keyboardShortcut("m", modifiers: [.command, .shift]).disabled(!model.isRecording && model.snapshot.playback == nil)
                Divider()
                Button("Play or Pause") { model.playPause() }.keyboardShortcut("p").disabled(model.snapshot.playback == nil)
            }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ n: Notification) {
        MainActor.assumeIsolated { AppModel.shared.start() }
    }

    // Closing the window must not end a recording.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated {
            if AppModel.shared.isRecording {
                let a = NSAlert()
                a.messageText = "A recording is in progress"
                a.informativeText = "Quitting stops the recording and saves it."
                a.addButton(withTitle: "Keep Recording")
                a.addButton(withTitle: "Stop and Quit")
                a.alertStyle = .critical
                guard a.runModal() == .alertSecondButtonReturn else { return .terminateCancel }
            }
            AppModel.shared.engine.shutdown {
                DispatchQueue.main.async { NSApp.reply(toApplicationShouldTerminate: true) }
            }
            return .terminateLater
        }
    }
}
