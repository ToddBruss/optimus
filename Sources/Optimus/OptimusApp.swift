import AppKit
import ServiceManagement
import SwiftUI
import UserNotifications

@main
struct OptimusApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var store = AppStore.shared
    @AppStorage("statusFloating") private var statusFloating = true

    var body: some Scene {
        Window("Optimus", id: "main") {
            RootView()
                .environmentObject(store)
                .frame(minWidth: 940, minHeight: 560)
                .remembersWindowFrame(as: "OptimusMainWindow")
        }
        .defaultSize(width: 1220, height: 780)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("New Task") {
                    // Lands on the composer of the current project, or the first one if none is open.
                    if case .project = store.selection {} else if let first = store.sortedProjects.first {
                        store.selection = .project(first.id)
                    }
                    store.selectedTaskID = nil
                    store.showMainWindow.send()
                }
                .keyboardShortcut("n")
                StartTaskCommand()
                Button("Add Project…") { ProjectPicker.addProject(to: store) }
                    .keyboardShortcut("o")
                Divider()
                Button("Search Tasks…") {
                    store.showMainWindow.send()
                    store.focusSearch.send()
                }
                .keyboardShortcut("f", modifiers: [.command, .option])
            }
            CommandGroup(after: .windowArrangement) {
                OpenStatusWindowButton()
                Button("Usage") { store.showUsage() }
                    .keyboardShortcut("u")
            }
        }

        Window("Optimus Status", id: "status") {
            StatusWindowView()
                .environmentObject(store)
                .frame(minWidth: 320, minHeight: 240)
                .remembersWindowFrame(as: "OptimusStatusWindow")
        }
        .defaultSize(width: 380, height: 460)
        .defaultPosition(.topTrailing)
        .windowLevel(statusFloating ? .floating : .normal)
        .windowResizability(.contentMinSize)

        MenuBarExtra {
            MenuBarView()
                .environmentObject(store)
        } label: {
            MenuBarLabel().environmentObject(store)
        }
        .menuBarExtraStyle(.window)

        Settings {
            SettingsView()
                .environmentObject(store)
        }
    }
}

/// The menu bar item is the one view that always exists, so it is also what reopens the main
/// window when something outside a window asks for it (a notification click, the New Task command).
struct MenuBarLabel: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: store.runningCount > 0 ? "bolt.fill" : "bolt")
            if store.runningCount > 0 { Text("\(store.runningCount)") }
            // Something is waiting on the user: failed, interrupted, or asking a question.
            if store.attentionCount > 0 {
                Image(systemName: "hand.raised.fill")
                Text("\(store.attentionCount)")
            }
        }
        .accessibilityLabel("Optimus: \(store.runningCount) running, \(store.attentionCount) need you")
        .onReceive(store.showMainWindow) {
            openWindow(id: "main")
            NSApp.activate(ignoringOtherApps: true)
        }
    }
}

struct OpenStatusWindowButton: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Status Window") { openWindow(id: "status") }
            .keyboardShortcut("s", modifiers: [.command, .shift])
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        if Bundle.main.bundleIdentifier != nil {
            UNUserNotificationCenter.current().delegate = self
        } else {
            // Running as a bare binary (swift run): still behave like a regular app.
            NSApp.setActivationPolicy(.regular)
            NSApp.activate(ignoringOtherApps: true)
        }
        DebugSnapshot.runIfRequested()
    }

    /// Optimus keeps working from the menu bar after its windows are closed.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated { AppStore.shared.saveNow() }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                didReceive response: UNNotificationResponse) async {
        let raw = response.notification.request.content.userInfo["task"] as? String
        let action = response.actionIdentifier
        let text = (response as? UNTextInputNotificationResponse)?.userText
        await MainActor.run {
            let id = raw.flatMap { UUID(uuidString: $0) }
            switch action {
            case UNNotificationDefaultActionIdentifier:
                // A click on the notification itself: show the task.
                if let id { AppStore.shared.reveal(id) }
                AppStore.shared.showMainWindow.send()
            case UNNotificationDismissActionIdentifier:
                break
            default:
                // One of its buttons: do that, and leave whatever is on screen alone.
                if let id { AppStore.shared.handleNotification(action: action, taskID: id, text: text) }
            }
        }
    }
}

enum ProjectPicker {
    @MainActor
    static func addProject(to store: AppStore) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Add Project"
        panel.message = "Choose the folder Claude Code should work in."
        guard panel.runModal() == .OK else { return }
        var last: UUID?
        for url in panel.urls { last = store.addProject(at: url) }
        if let last {
            store.selection = .project(last)
            store.selectedTaskID = nil
        }
    }
}

// MARK: - Settings

struct SettingsView: View {
    @EnvironmentObject var store: AppStore
    @AppStorage("statusFloating") private var statusFloating = true
    /// Looked up when the pane opens or the path changes, not on every redraw.
    @State private var found: String?
    @State private var opensAtLogin = false
    @State private var loginProblem: String?
    @State private var storage: Int64?

    var body: some View {
        Form {
            Section("Claude Code") {
                LabeledContent("Path to claude") {
                    TextField("Path to claude", text: $store.settings.claudePath, prompt: Text("Find automatically"))
                        .labelsHidden()
                        .font(.input)
                }
                Label(found ?? "Claude Code was not found. Install it, or enter the full path to claude above.",
                      systemImage: found == nil ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(found == nil ? Color.orange : Color.secondary)
                    .textSelection(.enabled)
            }
            Section("Storage") {
                LabeledContent("Logs, attachments and task copies") {
                    HStack {
                        Text(storage.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "Measuring…")
                            .foregroundStyle(.secondary)
                        Button("Show in Finder") { NSWorkspace.shared.open(store.supportDir) }
                    }
                }
                Text("Every task's full output is kept until the task is deleted. Deleting a task, from its project or the Archive, removes its logs and any copy of the project it worked in.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Background work") {
                Stepper("Run up to \(store.settings.maxConcurrent) tasks at once",
                        value: $store.settings.maxConcurrent, in: 1...12)
                Toggle("Notify me when a task finishes or needs me", isOn: $store.settings.notifications)
                Picker("When a task needs permission", selection: Binding(
                    get: { store.settings.approvalMinutes },
                    set: { store.settings.approvalWait = $0 })) {
                    Text("Ask me, refuse after 2 minutes").tag(2)
                    Text("Ask me, refuse after 5 minutes").tag(5)
                    Text("Ask me, refuse after 15 minutes").tag(15)
                    Text("Ask me, refuse after an hour").tag(60)
                    Text("Ask me, and wait for an answer").tag(-1)
                    Text("Don't ask: refuse at once").tag(0)
                }
                Text("A task whose permission mode doesn't cover something stops and asks, here and in a notification. If the question goes unanswered it is refused, the task carries on without it, and its later questions are refused at once until you look at the task again. Applies to tasks started from now on.")
                    .font(.caption).foregroundStyle(.secondary)
                Picker("Compact a task's history above", selection: Binding(
                    get: { store.settings.compactLimit },
                    set: { store.settings.compactAbove = $0 })) {
                    Text("Never").tag(0)
                    Text("100k tokens").tag(100_000)
                    Text("150k tokens").tag(150_000)
                    Text("250k tokens").tag(250_000)
                    Text("400k tokens").tag(400_000)
                }
                Text("Every step of a task re-reads its whole history. Past this size, Optimus has Claude replace the history with a summary when a pass ends, which makes later steps cheaper and quicker. Fine detail from early in the task can be lost.")
                    .font(.caption).foregroundStyle(.secondary)
                Toggle("Keep the Mac awake while a task is running", isOn: Binding(
                    get: { store.settings.keepAwake ?? false },
                    set: { store.settings.keepAwake = $0 }))
                Toggle("Keep the status window above other windows", isOn: $statusFloating)
                if Bundle.main.bundleIdentifier != nil {
                    Toggle("Open Optimus when I log in", isOn: Binding(
                        get: { opensAtLogin },
                        set: { setOpensAtLogin($0) }))
                    if let loginProblem {
                        Text(loginProblem).font(.caption).foregroundStyle(.orange)
                    }
                }
                Text("Closing the window leaves Optimus in the menu bar. Tasks that are running when you quit keep going on their own, and Optimus picks them back up the next time it opens. Queued tasks, continuous passes and schedules wait until then, so open Optimus at login if you rely on schedules.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .task { storage = await Task.detached { AppStore.storageUsed() }.value }
        .formStyle(.grouped)
        .frame(width: 520)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear {
            found = store.resolveClaudePath()
            opensAtLogin = SMAppService.mainApp.status == .enabled
        }
        .onChange(of: store.settings.claudePath) { found = store.resolveClaudePath() }
    }

    /// Adds Optimus to, or takes it out of, the login items in System Settings.
    private func setOpensAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            loginProblem = nil
        } catch {
            loginProblem = "Could not change this: \(error.localizedDescription) Login items are under General in System Settings."
        }
        opensAtLogin = SMAppService.mainApp.status == .enabled
    }
}

/// Puts a window back where it was, at the size it was, and records every move and resize in
/// user defaults. This is done by hand because the frame SwiftUI restores for these windows
/// can't be relied on.
private struct WindowFrameMemory: NSViewRepresentable {
    let name: String

    func makeNSView(context: Context) -> NSView { Probe(name: name) }
    func updateNSView(_ view: NSView, context: Context) {}

    final class Probe: NSView {
        private let key: String
        private var watching = false

        init(name: String) {
            // A test copy running on other data keeps its own record.
            let test = ProcessInfo.processInfo.environment["OPTIMUS_HOME"] != nil
            key = "windowFrame." + name + (test ? ".test" : "")
            super.init(frame: .zero)
        }
        required init?(coder: NSCoder) { fatalError("not used") }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window, !watching else { return }
            watching = true
            // After SwiftUI has placed the window, so this is what sticks.
            DispatchQueue.main.async { [weak self, weak window] in
                guard let self, let window else { return }
                self.restore(window)
                let center = NotificationCenter.default
                for event in [NSWindow.didMoveNotification, NSWindow.didEndLiveResizeNotification, NSWindow.didResizeNotification] {
                    center.addObserver(self, selector: #selector(self.save(_:)), name: event, object: window)
                }
            }
        }

        private func restore(_ window: NSWindow) {
            guard let text = UserDefaults.standard.string(forKey: key) else { return }
            let frame = NSRectFromString(text)
            // Only if it would still be reachable: the display it was on may be gone.
            guard frame.width >= 200, frame.height >= 150,
                  NSScreen.screens.contains(where: { $0.visibleFrame.intersection(frame).width > 80
                      && $0.visibleFrame.intersection(frame).height > 80 }) else { return }
            window.setFrame(frame, display: true)
        }

        @objc private func save(_ note: Notification) {
            guard let window = note.object as? NSWindow, !window.styleMask.contains(.fullScreen) else { return }
            UserDefaults.standard.set(NSStringFromRect(window.frame), forKey: key)
        }
    }
}

extension Font {
    /// Text being typed: a step above body, so it reads easily while writing.
    static let input = Font.title3
}

extension View {
    func remembersWindowFrame(as name: String) -> some View {
        background(WindowFrameMemory(name: name).frame(width: 0, height: 0))
    }
}
