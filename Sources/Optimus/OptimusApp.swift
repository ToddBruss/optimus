import AppKit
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
        }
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
        await MainActor.run {
            if let raw, let id = UUID(uuidString: raw) { AppStore.shared.reveal(id) }
            AppStore.shared.showMainWindow.send()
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

    var body: some View {
        Form {
            Section("Claude Code") {
                TextField("Path to claude", text: $store.settings.claudePath, prompt: Text("Find automatically"))
                Label(found ?? "Claude Code was not found. Install it, or enter the full path to claude above.",
                      systemImage: found == nil ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(found == nil ? Color.orange : Color.secondary)
                    .textSelection(.enabled)
            }
            Section("Background work") {
                Stepper("Run up to \(store.settings.maxConcurrent) tasks at once",
                        value: $store.settings.maxConcurrent, in: 1...12)
                Toggle("Notify me when a task finishes or needs me", isOn: $store.settings.notifications)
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
                Text("Closing the window leaves Optimus in the menu bar. Tasks that are running when you quit keep going on their own, and Optimus picks them back up the next time it opens. Queued tasks, continuous passes and schedules wait until then.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 520)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear { found = store.resolveClaudePath() }
        .onChange(of: store.settings.claudePath) { found = store.resolveClaudePath() }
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

extension View {
    func remembersWindowFrame(as name: String) -> some View {
        background(WindowFrameMemory(name: name).frame(width: 0, height: 0))
    }
}
