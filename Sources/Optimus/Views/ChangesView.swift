import AppKit
import SwiftUI

/// What a task has changed in its project, file by file. For a task working in a copy of its
/// own, this is also where its changes are applied to the project.
struct ChangesView: View {
    @EnvironmentObject var store: AppStore
    let task: AgentTask

    @State private var changes: TaskChanges?
    /// Files whose diff the user has opened or closed, against the default for their size.
    @State private var toggled: Set<String> = []
    @State private var applying = false
    @State private var outcome: ApplyOutcome?

    /// Changes are read again whenever the task moves on, and every few seconds while it works.
    private var reloadKey: String {
        "\(task.status.rawValue)|\(task.runs.count)|\(task.worktree?.appliedTree ?? "")|\(task.start?.tree ?? "")"
    }

    var body: some View {
        VStack(spacing: 0) {
            summary
            if let outcome { OutcomeBanner(outcome: outcome, projectName: projectName) { apply(markingConflicts: true) } }
            Divider()
            content
        }
        .background(Color(nsColor: .textBackgroundColor).opacity(0.5))
        .task(id: reloadKey) {
            await load()
            while task.status == .running, !Task.isCancelled {
                try? await Task.sleep(for: .seconds(4))
                if !Task.isCancelled { await load() }
            }
        }
    }

    private var projectName: String { store.project(task.projectID)?.name ?? "the project" }

    private func load() async {
        let fresh = await store.changes(for: task.id)
        if fresh != changes { changes = fresh }
    }

    private func apply(markingConflicts: Bool = false) {
        applying = true
        Task {
            outcome = await store.applyChanges(of: task.id, markingConflicts: markingConflicts)
            applying = false
            await load()
        }
    }

    // MARK: Summary

    private var summary: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(headline).font(.callout.weight(.semibold))
                    if let changes, !changes.files.isEmpty {
                        Text("+\(changes.additions)").foregroundStyle(DiffText.added)
                        Text("−\(changes.deletions)").foregroundStyle(DiffText.removed)
                    }
                }
                .font(.callout.monospacedDigit())
                Text(explanation)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            if let copy = task.worktree {
                Menu {
                    Button("Show Its Copy in Finder") { NSWorkspace.shared.open(URL(fileURLWithPath: copy.directory)) }
                    Button("Copy Branch Name") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(copy.branch, forType: .string)
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("The copy is on the branch \(copy.branch)")

                Button {
                    apply()
                } label: {
                    if applying { ProgressView().controlSize(.small) } else { Text("Apply to \(projectName)") }
                }
                .buttonStyle(.borderedProminent)
                .disabled(applying || task.status.isActive || (changes?.unapplied ?? 0) == 0)
                .help(task.status.isActive
                      ? "Wait for the task to finish, or stop it, before applying its changes"
                      : "Make these changes to the files in \(store.project(task.projectID)?.displayPath ?? "the project"). Nothing is committed.")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private var headline: String {
        guard let changes else { return "Reading changes…" }
        if changes.problem != nil { return "Changes" }
        let count = changes.files.count
        return count == 0 ? "No changes" : "\(count) file\(count == 1 ? "" : "s") changed"
    }

    private var explanation: String {
        if let copy = task.worktree {
            let pending = changes?.unapplied ?? 0
            if let applied = copy.appliedAt {
                // "now" alone reads oddly in a sentence.
                let relative = applied.formatted(.relative(presentation: .named))
                let when = relative == "now" ? "just now" : relative
                return pending == 0
                    ? "Everything here was applied to \(projectName) \(when)."
                    : "Applied to \(projectName) \(when); \(pending) file\(pending == 1 ? " has" : "s have") changed since."
            }
            return "This task works in a copy of its own, so \(projectName) is untouched until you apply these."
        }
        var text = "The files this task edited, compared with how they were when it began. Later changes to them, by you or another task, show here too. Files changed by a shell command aren't listed."
        if let outside = changes?.outside, outside > 0 {
            text += " \(outside) file\(outside == 1 ? "" : "s") it edited outside the repository can't be compared."
        }
        return text
    }

    // MARK: Files

    @ViewBuilder
    private var content: some View {
        if let changes {
            if let problem = changes.problem {
                EmptyState(symbol: "exclamationmark.triangle", title: "Can't show changes", message: problem)
            } else if changes.files.isEmpty {
                EmptyState(symbol: "plusminus", title: "No changes",
                           message: task.status.isActive ? "Files appear here as the task changes them."
                               : "This task didn't change any files\(task.worktree == nil ? " with its editing tools" : "").")
            } else {
                // Small sets of changes open ready to read; large ones as a list to pick from.
                let openByDefault = changes.files.reduce(0) { $0 + $1.lines.count } <= 400
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(changes.files) { file in
                            let open = toggled.contains(file.path) != openByDefault
                            FileChangeRow(change: file, open: open) {
                                if toggled.contains(file.path) { toggled.remove(file.path) } else { toggled.insert(file.path) }
                            }
                            .equatable()
                        }
                    }
                    .padding(16)
                }
            }
        } else {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

private struct OutcomeBanner: View {
    let outcome: ApplyOutcome
    let projectName: String
    var applyAnyway: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: symbol).foregroundStyle(color)
            VStack(alignment: .leading, spacing: 6) {
                Text(message).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                if case .conflicts = outcome {
                    Button("Apply Anyway, Marking the Conflicts", action: applyAnyway)
                        .help("Those files will hold both versions, between <<<<<<< and >>>>>>> lines, for you to choose between")
                }
            }
            Spacer(minLength: 0)
        }
        .font(.callout)
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(color.opacity(0.12))
        .overlay(alignment: .top) { Divider() }
    }

    private var symbol: String {
        switch outcome {
        case .applied: return "checkmark.circle.fill"
        case .conflicts, .appliedWithConflicts: return "exclamationmark.triangle.fill"
        case .failed: return "xmark.octagon.fill"
        }
    }

    private var color: Color {
        switch outcome {
        case .applied: return .green
        case .conflicts, .appliedWithConflicts: return .orange
        case .failed: return .red
        }
    }

    private var message: String {
        switch outcome {
        case .applied:
            return "Applied to \(projectName). Nothing was committed: review the changes there and commit them when you're happy."
        case .conflicts(let files):
            return "Nothing was applied. \(projectName) has changed in the same places since this task began, in:\n\(files.joined(separator: "\n"))"
        case .appliedWithConflicts(let files):
            return "Applied. These files now hold both versions, between <<<<<<< and >>>>>>> lines, for you to choose between:\n\(files.joined(separator: "\n"))"
        case .failed(let message):
            return "Nothing was applied. \(message)"
        }
    }
}

/// One changed file: a line to click, and its diff underneath when open.
struct FileChangeRow: View, Equatable {
    let change: Git.FileChange
    let open: Bool
    var toggle: () -> Void

    nonisolated static func == (a: FileChangeRow, b: FileChangeRow) -> Bool { a.change == b.change && a.open == b.open }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: toggle) {
                HStack(spacing: 8) {
                    Image(systemName: "chevron.right")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(open ? 90 : 0))
                    Text(kindLabel)
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(kindColor.opacity(0.18), in: RoundedRectangle(cornerRadius: 4))
                        .foregroundStyle(kindColor)
                    Text(change.path)
                        .font(.system(.callout, design: .monospaced))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 4)
                    if change.binary {
                        Text("binary").font(.caption).foregroundStyle(.secondary)
                    } else {
                        if change.additions > 0 { Text("+\(change.additions)").foregroundStyle(DiffText.added) }
                        if change.deletions > 0 { Text("−\(change.deletions)").foregroundStyle(DiffText.removed) }
                    }
                }
                .font(.caption.monospacedDigit())
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(kindLabel) \(change.path), \(change.additions) lines added, \(change.deletions) removed")

            if open {
                VStack(alignment: .leading, spacing: 6) {
                    if let from = change.oldPath {
                        Text("Renamed from \(from)").font(.caption).foregroundStyle(.secondary)
                    }
                    if change.binary {
                        Text("A binary file; its contents aren't shown.").font(.caption).foregroundStyle(.secondary)
                    } else if change.lines.isEmpty {
                        if change.oldPath == nil {
                            Text("An empty file.").font(.caption).foregroundStyle(.secondary)
                        }
                    } else {
                        Text(DiffText.attributed(change.lines))
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if change.truncated {
                        Text("Only the first \(Git.maxLinesPerFile) lines of this file's changes are shown.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding([.horizontal, .bottom], 10)
            }
        }
        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 8))
    }

    private var kindLabel: String {
        switch change.kind {
        case .added: return "Added"
        case .modified: return "Changed"
        case .deleted: return "Deleted"
        case .renamed: return "Renamed"
        }
    }

    private var kindColor: Color {
        switch change.kind {
        case .added: return DiffText.added
        case .modified: return .secondary
        case .deleted: return DiffText.removed
        case .renamed: return .purple
        }
    }
}

/// Colours the lines of a diff: added, removed, and the headers between hunks.
enum DiffText {
    static let added = CodeHighlighter.dynamic(light: 0x1A7F37, dark: 0x4AC26B)
    static let removed = CodeHighlighter.dynamic(light: 0xCF222E, dark: 0xFF7B72)
    static let hunk = CodeHighlighter.dynamic(light: 0x6639BA, dark: 0xB392F0)

    private final class Box { let value: AttributedString; init(_ value: AttributedString) { self.value = value } }
    private static let cache: NSCache<NSString, Box> = {
        let cache = NSCache<NSString, Box>()
        cache.countLimit = 200
        return cache
    }()

    /// The lines of `old` and `new` as a diff: unchanged ones with a space in front, the rest
    /// with a minus or a plus.
    static func lines(old: String, new: String) -> [String] {
        let before = old.components(separatedBy: "\n"), after = new.components(separatedBy: "\n")
        var removed = Set<Int>(), inserted = Set<Int>()
        for change in after.difference(from: before) {
            switch change {
            case .remove(let offset, _, _): removed.insert(offset)
            case .insert(let offset, _, _): inserted.insert(offset)
            }
        }
        var result: [String] = []
        var i = 0, j = 0
        while i < before.count || j < after.count {
            if i < before.count, removed.contains(i) {
                result.append("-" + before[i])
                i += 1
            } else if j < after.count, inserted.contains(j) {
                result.append("+" + after[j])
                j += 1
            } else if i < before.count, j < after.count {
                result.append(" " + before[i])
                i += 1
                j += 1
            } else {
                break
            }
        }
        return result
    }

    static func attributed(_ lines: [String]) -> AttributedString {
        let key = lines.joined(separator: "\n") as NSString
        if let hit = cache.object(forKey: key) { return hit.value }
        var result = AttributedString()
        for (index, line) in lines.enumerated() {
            var piece = AttributedString(index == lines.count - 1 ? line : line + "\n")
            if line.hasPrefix("@@") {
                piece.foregroundColor = hunk
            } else if line.hasPrefix("+") {
                piece.foregroundColor = added
            } else if line.hasPrefix("-") {
                piece.foregroundColor = removed
            } else if line.hasPrefix("\\") {
                piece.foregroundColor = .secondary
            }
            result += piece
        }
        cache.setObject(Box(result), forKey: key)
        return result
    }
}
