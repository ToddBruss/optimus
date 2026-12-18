import AppKit
import UniformTypeIdentifiers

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
        // OPTIMUS_TEST_ARCHIVE=<file>: with a few made-up finished tasks, drags one from a project's
        // list onto Archive in the sidebar and back onto its project, by handing the sidebar's drop
        // targets the same drag messages AppKit would, and writes what each answered and what the
        // store did. No pointer is moved. OPTIMUS_TEST_ARCHIVE_PNG=<path prefix> adds pictures.
        // Use it with OPTIMUS_HOME, so the made-up tasks stay out of real data, and run it from an
        // app bundle (the binary with Support/Info.plist beside it): the bare binary has no
        // declaration of the task type, and a drop there is taken but arrives empty.
        if let out = ProcessInfo.processInfo.environment["OPTIMUS_TEST_ARCHIVE"] {
            ArchiveDragTest.run(writingTo: out)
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
            ("archive", { store.selection = .archive }),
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

    static func capture(prefix: String, name: String) {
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

/// A drag as its destination sees it, for `ArchiveDragTest`.
@MainActor
private final class StagedDrag: NSObject, @preconcurrency NSDraggingInfo {
    let pasteboard: NSPasteboard
    var location: NSPoint
    weak var window: NSWindow?

    /// Each staged drag is a session of its own, as each real one is.
    static var sessions = 100
    let sequence: Int

    init(pasteboard: NSPasteboard, location: NSPoint, window: NSWindow) {
        Self.sessions += 1
        sequence = Self.sessions
        self.pasteboard = pasteboard
        self.location = location
        self.window = window
    }

    static var asked: [String] = []
    private func note(_ what: String) { if Self.asked.last != what { Self.asked.append(what) } }

    var draggingDestinationWindow: NSWindow? { note("window"); return window }
    var draggingSourceOperationMask: NSDragOperation { note("mask"); return [.copy, .move, .generic] }
    var draggingLocation: NSPoint { note("location"); return location }
    var draggedImageLocation: NSPoint { note("imageLocation"); return location }
    var draggedImage: NSImage? { note("image"); return nil }
    var draggingPasteboard: NSPasteboard { note("pasteboard"); return pasteboard }
    var draggingSource: Any? { note("source"); return ArchiveDragTest.sourceTable }
    var draggingSequenceNumber: Int { note("sequence"); return sequence }
    func slideDraggedImage(to screenPoint: NSPoint) {}
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    func enumerateDraggingItems(options enumOpts: NSDraggingItemEnumerationOptions = [], for view: NSView?,
                                classes classArray: [AnyClass], searchOptions: [NSPasteboard.ReadingOptionKey: Any] = [:],
                                using block: @escaping (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {
        note("enumerate \(classArray)")
        var stop = ObjCBool(false)
        for (index, item) in (pasteboard.pasteboardItems ?? []).enumerated() where !stop.boolValue {
            block(NSDraggingItem(pasteboardWriter: item), index, &stop)
        }
    }
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    func resetSpringLoading() {}

    /// What the destination last answered. A view that doesn't answer `draggingUpdated` itself
    /// has AppKit repeat this, which it reads from the drag.
    var lastAnswer: NSDragOperation = []
    @objc(_lastDragDestinationOperation) func lastDragDestinationOperation() -> UInt { lastAnswer.rawValue }
}

@MainActor
private enum ArchiveDragTest {
    static var log: [String] = []
    static var sourceTable: NSTableView?
    static let taskType = NSPasteboard.PasteboardType(UTType.optimusTask.identifier)

    static func after(_ seconds: Double, _ work: @escaping @MainActor () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { MainActor.assumeIsolated(work) }
    }

    static func window() -> NSWindow? {
        NSApp.windows.first { $0.title != "Optimus Status" && $0.canBecomeMain && $0.isVisible }
    }

    static func tables() -> [NSTableView] {
        func find(_ view: NSView) -> [NSTableView] {
            (view as? NSTableView).map { [$0] } ?? view.subviews.flatMap(find)
        }
        return window()?.contentView.map(find) ?? []
    }

    /// The first table with a row that can be dragged as a task, and that row's pasteboard content.
    static func pickUp(row wanted: Int) -> NSPasteboard? {
        for table in tables() {
            let source = table.dataSource
            for row in 0..<table.numberOfRows {
                let writer: NSPasteboardWriting?
                if let outline = table as? NSOutlineView, let item = outline.item(atRow: row) {
                    writer = outline.dataSource?.outlineView?(outline, pasteboardWriterForItem: item)
                } else {
                    writer = source?.tableView?(table, pasteboardWriterForRow: row)
                }
                guard let writer else { continue }
                // The drag pasteboard itself, as a real drag would use; nothing else is on it
                // unless something is being dragged at this very moment.
                let pasteboard = NSPasteboard(name: .drag)
                pasteboard.clearContents()
                pasteboard.writeObjects([writer])
                let types = pasteboard.types ?? []
                log.append("  \(type(of: table)) row \(row) can be dragged, carrying \(types.map(\.rawValue))")
                if types.contains(taskType), row == wanted {
                    let data = pasteboard.data(forType: taskType)
                    log.append("  it holds \(data.map { String(decoding: $0, as: UTF8.self) } ?? "no data")")
                    sourceTable = table
                    return pasteboard
                }
            }
        }
        return nil
    }

    /// The views SwiftUI puts inside the sidebar rows that take a drop, top row first. AppKit hands
    /// a drag to the deepest view registered for its type, which is one of these.
    static func dropTargets() -> [NSView] {
        func find(_ view: NSView) -> [NSView] {
            let here = String(describing: type(of: view)).contains("DraggingDestination")
                && !view.registeredDraggedTypes.isEmpty ? [view] : []
            return here + view.subviews.flatMap(find)
        }
        let sidebarWidth = tables().map { $0.convert($0.bounds, to: nil) }.filter { $0.minX == 0 }.map(\.width).first ?? 250
        return (window()?.contentView?.superview.map(find) ?? [])
            .filter { $0.convert($0.bounds, to: nil).maxX <= sidebarWidth }
            .sorted { $0.convert($0.bounds, to: nil).minY > $1.convert($1.bounds, to: nil).minY }
    }

    static func name(_ operation: NSDragOperation) -> String {
        if operation.isEmpty { return "refused" }
        var names: [String] = []
        if operation.contains(.copy) { names.append("copy") }
        if operation.contains(.move) { names.append("move") }
        if operation.contains(.generic) { names.append("generic") }
        if operation.contains(.link) { names.append("link") }
        return names.isEmpty ? "accepted (\(operation.rawValue))" : "accepted (\(names.joined(separator: "+")))"
    }

    /// Offers the drag to each sidebar drop target in turn, and drops it on the one named.
    /// Targets, top to bottom: Archive, then the projects in the sidebar's order.
    static func offer(_ pasteboard: NSPasteboard, dropOn wanted: Int) {
        guard let window = window() else { return }
        let targets = dropTargets()
        let conforms = UTType.optimusTask.conforms(to: .data)
        log.append("  \(targets.count) drop targets in the sidebar; the task type \(conforms ? "conforms" : "DOES NOT conform") to public.data, which they are registered for")
        for (index, target) in targets.enumerated() {
            let rect = target.convert(target.bounds, to: nil)
            // Left, middle and right of the row: a drop should be taken anywhere along it.
            var answers: [String] = []
            for x in [rect.minX + 4, rect.midX, rect.maxX - 4] {
                let drag = StagedDrag(pasteboard: pasteboard, location: NSPoint(x: x, y: rect.midY), window: window)
                drag.lastAnswer = target.draggingEntered(drag)
                answers.append(name(target.draggingUpdated(drag)))
                target.draggingExited(drag)
            }
            log.append("  target \(index) at y=\(Int(rect.minY)), \(Int(rect.width)) wide: left \(answers[0]), middle \(answers[1]), right \(answers[2])")
            if index == wanted {
                let drag = StagedDrag(pasteboard: pasteboard, location: NSPoint(x: rect.midX, y: rect.midY), window: window)
                drag.lastAnswer = target.draggingEntered(drag)
                drag.lastAnswer = target.draggingUpdated(drag)
                let ready = target.prepareForDragOperation(drag)
                let done = ready && target.performDragOperation(drag)
                target.concludeDragOperation(drag)
                log.append("  dropped on target \(index): prepare=\(ready) perform=\(done)")
            }
        }
        log.append("  the drag was asked for \(Set(StagedDrag.asked).sorted())")
        StagedDrag.asked = []
    }

    static func state(_ label: String) {
        let store = AppStore.shared
        let folders = store.archiveFolders.map { "\($0.project.name): \($0.tasks.map(\.title))" }
        let lists = store.sortedProjects.map { "\($0.name): \(store.tasks(for: $0.id).map(\.title))" }
        log.append("\(label): archive=\(folders) projects=\(lists) selection=\(String(describing: store.selection)) alert=\(store.alert ?? "none")")
    }

    static func run(writingTo out: String) {
        let store = AppStore.shared
        let prefix = ProcessInfo.processInfo.environment["OPTIMUS_TEST_ARCHIVE_PNG"]
        var alpha = UUID(), beta = UUID()
        var first = UUID()
        after(2) {
            let home = AppStore.supportFolder
            for folder in ["Alpha", "Beta"] {
                try? FileManager.default.createDirectory(at: home.appendingPathComponent(folder), withIntermediateDirectories: true)
            }
            alpha = store.addProject(at: home.appendingPathComponent("Alpha"))
            beta = store.addProject(at: home.appendingPathComponent("Beta"))
            @MainActor func finished(_ title: String, in project: UUID, _ status: TaskStatus = .completed) -> UUID {
                var task = AgentTask(projectID: project, title: title)
                task.status = status
                task.lastMessage = "Made-up result for \(title)."
                task.finishedAt = Date()
                store.tasks.append(task)
                store.transcripts[task.id] = [TranscriptEvent(kind: .userPrompt(title, auto: false)),
                                              TranscriptEvent(kind: .assistantText("Made-up result for \(title)."))]
                return task.id
            }
            _ = finished("Alpha older task", in: alpha)
            _ = finished("Beta task", in: beta, .failed)
            first = finished("Alpha newest task", in: alpha)
            // Still has work of its own waiting, so it must not be archivable.
            var waiting = AgentTask(projectID: beta, title: "Beta waiting task")
            waiting.pendingPrompts = [PendingPrompt(text: "later")]
            waiting.retryAt = .distantFuture
            store.tasks.append(waiting)
            store.selection = .project(alpha)
            store.selectedTaskID = first
            NSApp.activate(ignoringOtherApps: true)
            window()?.makeKeyAndOrderFront(nil)
            state("start")
            log.append("archiving a task with work waiting: \(store.archive(waiting.id)) alert=\(store.alert ?? "none")")
            store.alert = nil
        }
        after(3) {
            // Hold a drag over Archive for a moment, to picture how the row looks as a target.
            guard let prefix, let window = window(), let pasteboard = pickUp(row: 0),
                  let target = dropTargets().first else { return }
            let rect = target.convert(target.bounds, to: nil)
            let drag = StagedDrag(pasteboard: pasteboard, location: NSPoint(x: rect.midX, y: rect.midY), window: window)
            drag.lastAnswer = target.draggingEntered(drag)
            after(0.6) {
                DebugSnapshot.capture(prefix: prefix, name: "hover")
                target.draggingExited(drag)
            }
        }
        after(4) {
            log.append("project list, dragging its first row (the newest Alpha task) onto Archive:")
            guard let pasteboard = pickUp(row: 0) else { log.append("  no draggable task row"); return }
            offer(pasteboard, dropOn: 0)
        }
        after(5.5) {
            state("after dropping on Archive")
            store.selection = .archive
            store.selectedTaskID = first
        }
        after(7) {
            if let prefix { DebugSnapshot.capture(prefix: prefix, name: "archive") }
            log.append("archive list, dragging its task row onto Beta (not its project):")
            // Row 0 of the archive list is the Alpha folder; row 1 is the task inside it.
            guard let pasteboard = pickUp(row: 1) else { log.append("  no draggable task row"); return }
            offer(pasteboard, dropOn: 2)
            after(1) {
                state("after dropping on Beta")
                log.append("the same task onto Alpha (its project):")
                offer(pasteboard, dropOn: 1)
            }
        }
        after(10) {
            state("after dropping on Alpha")
            if let prefix { DebugSnapshot.capture(prefix: prefix, name: "restored") }
            try? log.joined(separator: "\n").write(toFile: out, atomically: true, encoding: .utf8)
        }
    }
}
