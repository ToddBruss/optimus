import AppKit

/// Development aid: when OPTIMUS_SNAPSHOT=<path prefix> is set, the app writes PNGs of its own
/// windows shortly after launch (first the Activity page, then the newest task) so the interface
/// can be checked without screen-recording permission.
@MainActor
enum DebugSnapshot {
    static func runIfRequested() {
        // OPTIMUS_TEST_TASK=<folder>|<model>|<prompt>|<follow-up>|…: runs a task in that folder,
        // sending each follow-up once the one before it has finished.
        if let spec = ProcessInfo.processInfo.environment["OPTIMUS_TEST_TASK"] {
            let parts = spec.components(separatedBy: "|")
            if parts.count >= 3 {
                let store = AppStore.shared
                let project = store.addProject(at: URL(fileURLWithPath: parts[0]))
                let id = store.createTask(projectID: project, prompt: parts[2], continuous: false,
                                          permissionMode: .bypassPermissions, model: parts[1], effort: "low")
                var rest = Array(parts.dropFirst(3))
                Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { timer in
                    MainActor.assumeIsolated {
                        guard let task = store.task(id), !task.status.isActive else { return }
                        if rest.isEmpty { timer.invalidate() } else { store.send(rest.removeFirst(), to: id) }
                    }
                }
            }
        }
        // OPTIMUS_TEST_CLEAR=<task id>,<task id>: clears those tasks' histories, as `/clear` does.
        if let ids = ProcessInfo.processInfo.environment["OPTIMUS_TEST_CLEAR"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                for id in ids.split(separator: ",").compactMap({ UUID(uuidString: String($0)) }) {
                    AppStore.shared.clearHistory(id)
                }
            }
        }
        guard let prefix = ProcessInfo.processInfo.environment["OPTIMUS_SNAPSHOT"], !prefix.isEmpty else { return }
        let store = AppStore.shared
        let steps: [(String, () -> Void)] = [
            ("activity", { store.selection = .activity }),
            ("task", { if let task = store.tasks.max(by: { $0.createdAt < $1.createdAt }) { store.reveal(task.id) } }),
            ("newtask", { store.selectedTaskID = nil }),
            ("skills", { store.selection = .library(.skill) }),
            ("config", { store.selection = .config }),
            ("schedules", { store.selection = .schedules }),
            ("usage", { store.selection = .usage }),
        ]
        // The Usage page fills in asynchronously; take one more picture once it has had time to.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0 + Double(steps.count) * 1.5 + 12) {
            capture(prefix: prefix, name: "usage-loaded")
        }
        for (n, step) in steps.enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0 + Double(n) * 1.5) {
                step.1()
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { capture(prefix: prefix, name: step.0) }
            }
        }
    }

    private static func capture(prefix: String, name: String) {
        for window in NSApp.windows where window.isVisible {
            guard let view = window.contentView?.superview ?? window.contentView,
                  let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { continue }
            view.cacheDisplay(in: view.bounds, to: rep)
            let title = window.title.isEmpty ? "untitled" : window.title.replacingOccurrences(of: " ", with: "-")
            try? rep.representation(using: .png, properties: [:])?
                .write(to: URL(fileURLWithPath: "\(prefix)-\(name)-\(title).png"))
        }
    }
}
