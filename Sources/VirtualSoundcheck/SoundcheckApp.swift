import AppKit
import SwiftUI

struct SoundcheckApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var model = AppModel.shared

    var body: some Scene {
        Window("Virtual Soundchecker", id: "main") {
            RootView().environmentObject(model)
                .frame(minWidth: 1000, minHeight: 620)
                .preferredColorScheme(.dark)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1280, height: 800)
        .commands {
            CommandGroup(replacing: .newItem) { ProjectCommands(model: model, shortcuts: true) }
            CommandMenu("Control") {
                Button("Start Recording") { model.record() }.keyboardShortcut("r").disabled(model.isRecording || model.locked)
                Button("Stop Recording…") { model.confirmStop() }.keyboardShortcut(".").disabled(!model.isRecording || model.locked)
                Button("Add Marker") { model.marker() }.keyboardShortcut("m", modifiers: [.command, .shift]).disabled(!model.isRecording && model.snapshot.playback == nil || model.locked)
                Divider()
                Button("Play or Pause") { model.playPause() }.keyboardShortcut("p").disabled(model.snapshot.playback == nil || model.locked)
                Divider()
                Button(model.locked ? "Unlock Window" : "Lock Window") { model.locked.toggle() }.keyboardShortcut("l", modifiers: [.command, .shift])
            }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ n: Notification) {
        MainActor.assumeIsolated { AppModel.shared.start() }
    }

    // Projects and templates opened from Finder or the Dock.
    func application(_ application: NSApplication, open urls: [URL]) {
        MainActor.assumeIsolated { if let u = urls.first(where: \.isFileURL) { AppModel.shared.openProject(u) } }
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
            AppModel.shared.saveNow()
            AppModel.shared.engine.shutdown {
                DispatchQueue.main.async { NSApp.reply(toApplicationShouldTerminate: true) }
            }
            return .terminateLater
        }
    }
}
