import AppKit
import SoundcheckKit
import SwiftUI
import UniformTypeIdentifiers

extension UTType {
    static let project = UTType(exportedAs: "com.virtualsoundcheck.project")
    static let template = UTType(exportedAs: "com.virtualsoundcheck.template")
}

/// Projects are files the person saves. The settings in use are kept separately and continuously, so nothing here can
/// affect a recording, a schedule or recovery after a crash.
extension AppModel {
    var templates: TemplateLibrary { TemplateLibrary(folder: Paths.support.appendingPathComponent("Templates")) }
    var projectURL: URL? { config.projectPath.map { URL(fileURLWithPath: $0) } }
    var projectName: String { projectURL.map(Self.name) ?? "Untitled project" }
    static func name(_ url: URL) -> String { url.deletingPathExtension().lastPathComponent }

    /// True when the current project file does not hold the current setup.
    var projectEdited: Bool {
        guard projectURL != nil else { return !config.channels.isEmpty }
        guard projectChecked else { return false }
        return projectOnDisk?.setup != Project(config).setup
    }
    var canSwitchProject: Bool { !isRecording && !locked }

    /// Reads the current project once at launch, off the main thread: its drive may be slow or gone.
    func checkProject() {
        guard let url = projectURL else { projectChecked = true; return }
        DispatchQueue.global(qos: .utility).async {
            let p = try? Project.read(url)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    let m = AppModel.shared
                    guard !m.projectChecked else { return }
                    m.projectOnDisk = p
                    m.projectChecked = true
                }
            }
        }
    }

    // MARK: Saving

    @discardableResult func saveProject() -> Bool {
        guard let url = projectURL else { return saveProjectAs() }
        return write(to: url)
    }

    @discardableResult func saveProjectAs() -> Bool {
        guard let url = askWhere("Save Project", projectURL.map(Self.name) ?? "My Project") else { return false }
        return write(to: url)
    }

    private func write(to url: URL) -> Bool {
        let p = Project(config, recording: snapshot.playback?.folder.path ?? projectOnDisk?.recording)
        do { try p.write(to: url) } catch {
            errorMessage = "“\(Self.name(url))” could not be saved: \(error.localizedDescription)"
            return false
        }
        projectOnDisk = p
        projectChecked = true
        config.setProject(url)
        return true
    }

    func saveTemplate() {
        let a = NSAlert(), field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        a.messageText = "Save as Template"
        a.informativeText = "New projects made from it start with this console, channel list, mix and recording options."
        field.stringValue = projectURL.map(Self.name) ?? ""
        field.placeholderString = "Template name"
        a.accessoryView = field
        a.addButton(withTitle: "Save"); a.addButton(withTitle: "Cancel")
        a.window.initialFirstResponder = field
        guard a.runModal() == .alertFirstButtonReturn else { return }
        let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { errorMessage = "The template needs a name."; return }
        if FileManager.default.fileExists(atPath: templates.url(name).path),
           !confirm("Replace the template “\(name)”?", "Projects already made from it are not affected.", "Replace") { return }
        do { try templates.save(Project(config), as: name) } catch { errorMessage = "The template could not be saved: \(error.localizedDescription)" }
        objectWillChange.send()     // the template menus read the folder
    }

    func deleteTemplate(_ url: URL) {
        guard confirm("Delete the template “\(Self.name(url))”?", "It moves to the Trash. Projects made from it are not affected.", "Delete") else { return }
        do { try FileManager.default.trashItem(at: url, resultingItemURL: nil) } catch { errorMessage = "The template could not be deleted: \(error.localizedDescription)" }
        objectWillChange.send()
    }

    // MARK: Opening

    /// Creates the file first, so a new project exists from the start. `template` nil makes an empty one.
    func newProject(from template: URL?) {
        guard mayLeaveProject() else { return }
        do {
            let start = try template.map(Project.read) ?? Project.blank(from: config)
            guard let url = askWhere("Create", template.map(Self.name) ?? "New Project") else { return }
            let (c, kept) = start.applied(to: config), p = Project(c)
            try p.write(to: url)
            show(p, c, url, note: kept ? folderNote(start) : nil)
        } catch { errorMessage = "The project could not be created: \(error.localizedDescription)" }
    }

    func chooseProject() {
        guard mayLeaveProject() else { return }
        let p = NSOpenPanel()
        p.allowedContentTypes = [.project]
        p.prompt = "Open"
        guard p.runModal() == .OK, let url = p.url else { return }
        load(url)
    }

    /// From the recent list, Finder or the Dock.
    func openProject(_ url: URL) {
        guard started else { openWhenStarted = url; return }
        if url.pathExtension == Project.templateExtension { newProject(from: url); return }
        guard mayLeaveProject() else { return }
        load(url)
    }

    private func load(_ url: URL) {
        do {
            let p = try Project.read(url), (c, kept) = p.applied(to: config)
            show(p, c, url, note: kept ? folderNote(p) : nil)
        } catch {
            config.recentProjects.removeAll { $0 == url.path }
            errorMessage = "“\(Self.name(url))” could not be opened: \(error.localizedDescription)"
        }
    }

    private func folderNote(_ p: Project) -> String {
        "The recordings folder of this project is not available: \(p.setup.primaryFolder)\n\nRecordings will keep going to \(config.primaryFolder)"
    }

    private func show(_ p: Project, _ c: AppConfig, _ url: URL, note: String?) {
        // A scheduled service may have started while a dialog was open. It keeps its setup.
        guard !isRecording else { errorMessage = "A recording is running. Open the project when it has finished."; return }
        forgetFinishedTake()
        projectOnDisk = p
        projectChecked = true
        var c = c
        c.setProject(url)
        config = c                  // applies it, before anything is loaded below
        engine.unload()
        refreshSessions()
        errorMessage = note
        guard let path = p.recording else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            guard let s = SessionLibrary.read(URL(fileURLWithPath: path)) else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    let m = AppModel.shared
                    // Unless something else has happened since.
                    if m.config.projectPath == url.path, !m.isRecording, m.projectOnDisk?.recording == path { m.load(s) }
                }
            }
        }
    }

    /// Offers to save what would be replaced. False means stay here.
    private func mayLeaveProject() -> Bool {
        guard !isRecording else { errorMessage = "Stop the recording before changing projects."; return false }
        guard projectEdited else {
            // Come back to the recording that is open now, not the one from the last save.
            if let url = projectURL, var p = projectOnDisk, let now = snapshot.playback?.folder.path, p.recording != now { p.recording = now; try? p.write(to: url) }
            return true
        }
        let a = NSAlert()
        a.messageText = projectURL == nil ? "Save the current setup as a project?" : "Save the changes to “\(projectName)”?"
        a.informativeText = "Your channel list, mix and audio settings are about to be replaced. Recordings are not affected."
        a.addButton(withTitle: "Save"); a.addButton(withTitle: "Cancel"); a.addButton(withTitle: "Don't Save")
        switch a.runModal() {
        case .alertFirstButtonReturn: return saveProject()
        case .alertThirdButtonReturn: return true
        default: return false
        }
    }

    private func askWhere(_ prompt: String, _ name: String) -> URL? {
        let p = NSSavePanel()
        p.allowedContentTypes = [.project]
        p.nameFieldStringValue = name
        p.canCreateDirectories = true
        p.isExtensionHidden = true
        p.prompt = prompt == "Create" ? "Create" : "Save"
        p.message = prompt == "Create" ? "Choose a name and a place for the new project" : ""
        return p.runModal() == .OK ? p.url : nil
    }

    private func confirm(_ title: String, _ text: String, _ action: String) -> Bool {
        let a = NSAlert()
        a.messageText = title; a.informativeText = text
        a.addButton(withTitle: action); a.addButton(withTitle: "Cancel")
        return a.runModal() == .alertFirstButtonReturn
    }
}

/// The same commands in the File menu, with shortcuts, and in the window.
struct ProjectCommands: View {
    @ObservedObject var model: AppModel
    var shortcuts = false

    var body: some View {
        let templates: [URL] = model.templates.list(), recent: [String] = model.config.recentProjects
        Group {
            key(Button("New Project…") { model.newProject(from: nil) }, "n")
            Menu("New from Template") {
                ForEach(templates, id: \.self) { (t: URL) in Button(AppModel.name(t)) { model.newProject(from: t) } }
                if templates.isEmpty { Text("No templates yet") }
            }
            key(Button("Open Project…") { model.chooseProject() }, "o")
            Menu("Open Recent") {
                ForEach(recent, id: \.self) { (p: String) in Button(AppModel.name(URL(fileURLWithPath: p))) { model.openProject(URL(fileURLWithPath: p)) } }
                if recent.isEmpty { Text("No recent projects") }
            }
        }.disabled(!model.canSwitchProject)
        Divider()
        Group {
            key(Button(model.projectURL == nil ? "Save Project…" : "Save Project") { model.saveProject() }, "s")
            key(Button("Save Project As…") { model.saveProjectAs() }, "s", [.command, .shift])
            Divider()
            Button("Save as Template…") { model.saveTemplate() }
            if !templates.isEmpty {
                Menu("Delete Template") { ForEach(templates, id: \.self) { (t: URL) in Button("\(AppModel.name(t))…") { model.deleteTemplate(t) } } }
            }
        }.disabled(model.locked)
    }

    @ViewBuilder private func key(_ b: some View, _ k: KeyEquivalent, _ m: EventModifiers = .command) -> some View {
        if shortcuts { b.keyboardShortcut(k, modifiers: m) } else { b }
    }
}

struct ProjectMenu: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        let edited: Bool = model.projectEdited
        return HStack(spacing: 6) {
            Menu { ProjectCommands(model: model) } label: { Label(model.projectName, systemImage: "folder").lineLimit(1).truncationMode(.middle) }
                .menuStyle(.borderlessButton).tint(Theme.text).font(.system(size: 12, weight: .medium)).frame(maxWidth: 170).fixedSize(horizontal: true, vertical: false)
            if edited { Text("Not saved").font(.system(size: 11, weight: .medium)).foregroundStyle(Theme.amber).fixedSize() }
        }
        .help(model.projectURL?.path ?? "Save this setup as a project to come back to it later")
        .accessibilityLabel("Project: \(model.projectName)\(edited ? ", not saved" : "")")
    }
}
