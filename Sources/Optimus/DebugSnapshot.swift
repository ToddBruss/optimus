import AppKit

/// Development aid: when OPTIMUS_SNAPSHOT=<path prefix> is set, the app writes PNGs of its own
/// windows shortly after launch (first the Activity page, then the newest task) so the interface
/// can be checked without screen-recording permission.
@MainActor
enum DebugSnapshot {
    static func runIfRequested() {
        // OPTIMUS_TEST_COMPACT=<tokens>: sets the compaction limit, to trigger it on a small task.
        if let limit = ProcessInfo.processInfo.environment["OPTIMUS_TEST_COMPACT"].flatMap({ Int($0) }) {
            AppStore.shared.settings.compactAbove = limit
        }
        // OPTIMUS_TEST_TASK=<folder>|<model>|<prompt>|<follow-up>|…: runs a task in that folder,
        // sending each follow-up once the one before it has finished.
        if let spec = ProcessInfo.processInfo.environment["OPTIMUS_TEST_TASK"] {
            let parts = spec.components(separatedBy: "|")
            if parts.count >= 3 {
                let store = AppStore.shared
                let project = store.addProject(at: URL(fileURLWithPath: parts[0]))
                // An empty first prompt means: carry on with the newest task already there.
                let id: UUID
                if parts[2].isEmpty, let newest = store.tasks.max(by: { $0.createdAt < $1.createdAt }) {
                    id = newest.id
                } else {
                    id = store.createTask(projectID: project, prompt: parts[2], continuous: false,
                                          permissionMode: .bypassPermissions, model: parts[1], effort: "low")
                }
                var rest = Array(parts.dropFirst(3))
                Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { timer in
                    MainActor.assumeIsolated {
                        guard let task = store.task(id), !task.status.isActive else { return }
                        if rest.isEmpty { timer.invalidate(); return }
                        // "WARM:" starts the process first and sends three seconds later, as typing would.
                        let next = rest.removeFirst()
                        if next.hasPrefix("WARM:") {
                            store.prewarm(id)
                            let text = String(next.dropFirst(5))
                            rest.insert(text, at: 0)
                            timer.fireDate = Date().addingTimeInterval(3)
                        } else { store.send(next, to: id) }
                    }
                }
            }
        }
        // OPTIMUS_TEST_RECALL=<file>: in the newest task's message box, presses ↑, types over
        // the recalled prompt, presses Return, and writes what was sent to the file.
        if let out = ProcessInfo.processInfo.environment["OPTIMUS_TEST_RECALL"] {
            let store = AppStore.shared
            var log: [String] = []
            func field() -> NSTextField? {
                func find(_ view: NSView) -> NSTextField? {
                    if let f = view as? NSTextField, f.isEditable { return f }
                    for sub in view.subviews { if let f = find(sub) { return f } }
                    return nil
                }
                return NSApp.windows.first { $0.title != "Optimus Status" && $0.contentView != nil && find($0.contentView!) != nil }
                    .flatMap { find($0.contentView!) }
            }
            func key(_ code: UInt16, _ chars: String, in window: NSWindow) {
                for type in [NSEvent.EventType.keyDown, .keyUp] {
                    if let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                    windowNumber: window.windowNumber, context: nil, characters: chars,
                                                    charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code) {
                        window.sendEvent(event)
                    }
                }
            }
            func after(_ seconds: Double, _ work: @escaping () -> Void) { DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work) }
            after(2) {
                if let task = store.tasks.max(by: { $0.createdAt < $1.createdAt }) { store.reveal(task.id) }
            }
            func type(_ text: String) {
                guard let f = field(), let w = f.window else { log.append("no field"); return }
                w.makeKeyAndOrderFront(nil)
                if !(w.firstResponder is NSTextView) { w.makeFirstResponder(f) }
                if let editor = w.firstResponder as? NSTextView {
                    editor.selectAll(nil)
                    editor.insertText(text, replacementRange: editor.selectedRange())
                } else { log.append("no editor") }
            }
            func press(_ code: UInt16, _ chars: String) { if let w = field()?.window { key(code, chars, in: w) } }
            func note(_ label: String) {
                let task = store.tasks.max(by: { $0.createdAt < $1.createdAt })
                log.append("\(label): field=[\(field()?.stringValue ?? "?")] status=\(task?.status.rawValue ?? "?") runs=\(task?.runs.suffix(3).map { String($0.prompt.prefix(28)) } ?? []) queued=\(task?.pendingPrompts.map { String($0.text.prefix(28)) } ?? [])")
            }
            let useEsc = ProcessInfo.processInfo.environment["OPTIMUS_TEST_ESC"] != nil
            after(3.5) { type("Run the shell command: sleep 25; echo ORIGINAL") }
            after(4.0) { press(36, "\r") }
            after(7.0) { note("running") ; if useEsc { press(53, "\u{1B}") } else if let t = store.tasks.max(by: { $0.createdAt < $1.createdAt }) { store.stop(t.id) } }
            after(9.5) { note("after stop"); press(126, "\u{F700}") }
            after(10.5) { note("after up"); type("Reply with just the word EDITED") }
            after(11.5) { note("after typing"); press(36, "\r") }
            after(14) {
                note("after send")
                try? log.joined(separator: "\n").write(toFile: out, atomically: true, encoding: .utf8)
            }
        }
        // OPTIMUS_TEST_START=<file>: types a prompt into the new-task composer, chooses File >
        // Start Task, and writes what the menu item and the store did to the file.
        // OPTIMUS_TEST_CLAUDE=<path> stands in for claude, so no real pass is run.
        if let out = ProcessInfo.processInfo.environment["OPTIMUS_TEST_START"] {
            let store = AppStore.shared
            if let fake = ProcessInfo.processInfo.environment["OPTIMUS_TEST_CLAUDE"] { store.settings.claudePath = fake }
            var log: [String] = []
            func after(_ seconds: Double, _ work: @escaping () -> Void) { DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work) }
            func window() -> NSWindow? { NSApp.windows.first { $0.title != "Optimus Status" && $0.canBecomeMain && $0.isVisible } }
            func editor() -> NSTextView? {
                func find(_ view: NSView) -> NSTextView? {
                    if let t = view as? NSTextView, t.isEditable { return t }
                    for sub in view.subviews { if let t = find(sub) { return t } }
                    return nil
                }
                return window()?.contentView.flatMap(find)
            }
            func command() -> NSMenuItem? {
                for top in NSApp.mainMenu?.items ?? [] {
                    if let menu = top.submenu { menu.delegate?.menuNeedsUpdate?(menu); menu.update() }
                    if let item = top.submenu?.items.first(where: { $0.title == "Start Task" }) { return item }
                }
                return nil
            }
            func note(_ label: String) {
                let item = command()
                log.append("\(label): command=\(item.map { "\($0.isEnabled ? "enabled" : "dimmed") in \($0.menu?.title ?? "?") key=[\($0.keyEquivalent == "\r" ? "return" : $0.keyEquivalent)]" } ?? "missing") tasks=\(store.tasks.map { "\($0.title.prefix(30)) (\($0.status.rawValue))" }) editor=[\(editor()?.string ?? "none")] draft=[\(store.promptDrafts.values.first ?? "")] active=\(NSApp.isActive) key=\(window()?.isKeyWindow ?? false)")
            }
            after(2) {
                let project = store.sortedProjects.first?.id ?? store.addProject(at: URL(fileURLWithPath: NSTemporaryDirectory()))
                store.selection = .project(project)
                store.selectedTaskID = nil
                NSApp.activate(ignoringOtherApps: true)
                window()?.makeKeyAndOrderFront(nil)
            }
            // With OPTIMUS_TEST_KEY the menu is left alone and ⌘↩ is pressed instead.
            let useKey = ProcessInfo.processInfo.environment["OPTIMUS_TEST_KEY"] != nil
            after(3.5) {
                if !useKey { note("empty composer") }
                if let editor = editor() {
                    editor.window?.makeFirstResponder(editor)
                    editor.insertText("Reply with just the word STARTED", replacementRange: editor.selectedRange())
                }
            }
            after(4.5) {
                if useKey {
                    if let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                                                    timestamp: ProcessInfo.processInfo.systemUptime,
                                                    windowNumber: window()?.windowNumber ?? 0, context: nil, characters: "\r",
                                                    charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36) {
                        NSApp.sendEvent(event)
                    }
                } else {
                    note("after typing")
                    if let item = command(), let menu = item.menu { menu.performActionForItem(at: menu.index(of: item)) }
                }
            }
            after(7) {
                note(useKey ? "after ⌘↩" : "after choosing it")
                try? log.joined(separator: "\n").write(toFile: out, atomically: true, encoding: .utf8)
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
