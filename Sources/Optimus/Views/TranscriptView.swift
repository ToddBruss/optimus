import AppKit
import SwiftUI

struct TranscriptView: View {
    let events: [TranscriptEvent]
    let isRunning: Bool
    let activity: String

    /// Rows are built eagerly (a lazy stack leaves long transcripts blank when opened at the end),
    /// so only the most recent ones are drawn until the reader asks for more.
    @State private var visibleCount = 250
    private static let pageSize = 250
    /// False once the reader scrolls up, so new output doesn't yank them back down.
    @State private var followsEnd = true

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    let hidden = max(0, events.count - visibleCount)
                    if hidden > 0 {
                        Button("Show \(min(hidden, Self.pageSize)) earlier items (\(hidden) hidden)") {
                            visibleCount += Self.pageSize
                        }
                        .buttonStyle(.link)
                        .frame(maxWidth: .infinity, alignment: .center)
                    }
                    ForEach(events.suffix(visibleCount)) { EventRow(event: $0) }
                    if isRunning {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text(activity.isEmpty ? "Working…" : activity)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    Color.clear.frame(height: 1).id("bottom")
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            // Jump to the newest content explicitly. Anchoring the scroll view to the bottom instead
            // leaves a long, lazily-built transcript blank when it first opens.
            .onAppear { scrollToEnd(proxy) }
            .onChange(of: events.count) {
                // The reader's own message always brings the view back to the end.
                if let last = events.last, case .userPrompt(_, auto: false) = last.kind { followsEnd = true }
                if followsEnd { scrollToEnd(proxy) }
            }
            .onScrollGeometryChange(for: Bool.self) { geometry in
                // Before the view has been given its size there is no "scrolled up" to speak of.
                geometry.containerSize.height <= 0
                    || geometry.contentOffset.y + geometry.containerSize.height >= geometry.contentSize.height - 120
            } action: { _, atEnd in
                followsEnd = atEnd
            }
            .overlay(alignment: .bottomTrailing) {
                if !followsEnd {
                    Button {
                        followsEnd = true
                        scrollToEnd(proxy)
                    } label: {
                        Label("Latest", systemImage: "arrow.down")
                            .font(.callout.weight(.medium))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(.regularMaterial, in: Capsule())
                            .overlay(Capsule().stroke(Color.primary.opacity(0.12)))
                    }
                    .buttonStyle(.plain)
                    .padding(14)
                    .help("Jump to the latest output")
                }
            }
        }
        .background(Color(nsColor: .textBackgroundColor).opacity(0.5))
    }
}

extension TranscriptView {
    fileprivate func scrollToEnd(_ proxy: ScrollViewProxy) {
        proxy.scrollTo("bottom", anchor: .bottom)
        // Row heights are only estimates until they are laid out, so settle once more afterwards.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            proxy.scrollTo("bottom", anchor: .bottom)
        }
    }
}

struct EventRow: View {
    let event: TranscriptEvent

    var body: some View {
        switch event.kind {
        case .userPrompt(let text, let auto):
            if auto {
                Label(text == AppStore.compactPrompt ? "Optimus compacted the history to save tokens" : "Optimus asked Claude to keep going",
                      systemImage: text == AppStore.compactPrompt ? "arrow.down.right.and.arrow.up.left" : "repeat")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
            } else {
                Text(text)
                    .textSelection(.enabled)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Color.accentColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 10))
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .padding(.leading, 60)
            }

        case .attachments(let paths):
            HStack(spacing: 8) {
                ForEach(paths, id: \.self) { path in
                    AttachmentThumbnail(path: path, height: 110)
                        .onTapGesture { NSWorkspace.shared.open(URL(fileURLWithPath: path)) }
                        .help("Open in Preview")
                }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)

        case .assistantText(let text):
            MarkdownText(text: text)

        case .thinking(let text):
            DisclosureGroup {
                Text(text)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 4)
            } label: {
                Label("Thinking", systemImage: "brain")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

        case .tool(let call):
            ToolRow(call: call)

        case .result(let info):
            HStack(spacing: 8) {
                Image(systemName: info.isError ? "xmark.circle" : "checkmark.circle")
                    .foregroundStyle(info.isError ? .red : .green)
                Text(resultLine(info))
                VStack { Divider() }
            }
            .font(.caption)
            .foregroundStyle(.secondary)

        case .error(let text):
            // The message is in the normal text colour: red on a red tint is hard to read. The
            // icon, tint and outline are what mark it as an error.
            Label {
                Text(text).textSelection(.enabled)
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
            }
            .font(.callout)
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.red.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.red.opacity(0.35)))

        case .note(let text):
            Label(text, systemImage: "info.circle")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    private func resultLine(_ info: ResultInfo) -> String {
        var parts = [info.isError ? "Pass ended with an error" : "Pass finished"]
        if info.turns > 0 { parts.append(info.turns == 1 ? "1 turn" : "\(info.turns) turns") }
        if info.durationMs > 0 {
            let seconds = Int(info.durationMs / 1000)
            parts.append(seconds >= 60 ? "\(seconds / 60)m \(seconds % 60)s" : "\(seconds)s")
        }
        if let cost = info.addedCostUSD, cost > 0 { parts.append(formatCost(cost)) }
        return parts.joined(separator: " · ")
    }
}

/// Reads back the whole of a tool result that is shown cut short. Set by whatever shows a task.
private struct FullToolResultKey: EnvironmentKey {
    static let defaultValue: (@MainActor (String) async -> String?)? = nil
}

extension EnvironmentValues {
    var fullToolResult: (@MainActor (String) async -> String?)? {
        get { self[FullToolResultKey.self] }
        set { self[FullToolResultKey.self] = newValue }
    }
}

struct ToolRow: View {
    let call: ToolCall
    // Development aid: OPTIMUS_SNAPSHOT_OPEN starts every call opened out, for a picture.
    @State private var expanded = ProcessInfo.processInfo.environment["OPTIMUS_SNAPSHOT_OPEN"] != nil
    @Environment(\.fullToolResult) private var readFullResult
    @State private var fullResult: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                expanded.toggle()
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: symbol)
                        .foregroundStyle(call.isError ? Color.red : Color.secondary)
                        .frame(width: 16)
                    Text(call.name)
                        .font(.system(.callout, design: .monospaced).weight(.semibold))
                    Text(call.summary)
                        .font(.system(.callout, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 4)
                    if !call.steps.isEmpty {
                        Text(call.steps.count == 1 ? "1 step" : "\(call.steps.count) steps")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .help("What the subagent said and did. Click to show it.")
                    }
                    if call.isError {
                        Text("error").font(.caption).foregroundStyle(.red)
                    }
                    Image(systemName: "chevron.right")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if expanded {
                VStack(alignment: .leading, spacing: 8) {
                    if let edits = call.edits, !edits.isEmpty {
                        // What changed reads better as a change than as the tool's raw input.
                        ForEach(Array(edits.enumerated()), id: \.offset) { index, edit in
                            if edit.old.isEmpty {
                                block("Contents", edit.new, mode: CodeHighlighter.mode(forPath: call.summary))
                            } else {
                                diff(edits.count > 1 ? "Change \(index + 1) of \(edits.count)" : "Change", edit)
                            }
                        }
                    } else if !call.input.isEmpty {
                        block("Input", call.input, mode: .code)
                    }
                    if !call.steps.isEmpty {
                        // The subagent's own work, set in from the task's with a rule down the side.
                        VStack(alignment: .leading, spacing: 3) {
                            Text("SUBAGENT")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.tertiary)
                            VStack(alignment: .leading, spacing: 8) {
                                ForEach(call.steps) { EventRow(event: $0) }
                            }
                            .padding(.leading, 10)
                            .overlay(alignment: .leading) {
                                Rectangle().fill(Color.primary.opacity(0.15)).frame(width: 2)
                            }
                        }
                    }
                    if let result = call.result, !result.isEmpty { block("Result", result, mode: resultMode) }
                    if call.resultTruncated, let readFullResult {
                        Button("Show the Whole Result") {
                            Task { fullResult = await readFullResult(call.toolUseID) ?? "The rest of this result is no longer in the task's log." }
                        }
                        .buttonStyle(.link)
                        .font(.caption)
                    }
                }
                .padding([.horizontal, .bottom], 10)
            }
        }
        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 8))
        .sheet(isPresented: Binding(get: { fullResult != nil }, set: { if !$0 { fullResult = nil } })) {
            FullResultSheet(title: "\(call.name) result", text: fullResult ?? "")
        }
    }

    private func diff(_ title: String, _ edit: FileEdit) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title.uppercased())
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.tertiary)
            ScrollView {
                Text(DiffText.attributed(DiffText.lines(old: edit.old, new: edit.new)))
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 220)
        }
    }

    /// File contents get full colouring; command output and messages only the light touch.
    private var resultMode: CodeHighlighter.Mode {
        guard !call.isError, ["Read", "Write", "Edit", "NotebookEdit"].contains(call.name) else { return .output }
        return CodeHighlighter.mode(forPath: call.summary)
    }

    private func block(_ title: String, _ text: String, mode: CodeHighlighter.Mode) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title.uppercased())
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.tertiary)
            ScrollView {
                Text(RenderCache.highlight(text, mode: mode, gutter: true))
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 220)
        }
    }

    private var symbol: String {
        switch call.name {
        case "Bash": return "terminal"
        case "Read": return "doc.text"
        case "Edit", "Write", "NotebookEdit": return "pencil"
        case "Grep", "Glob": return "magnifyingglass"
        case "Task", "Agent": return "person.2"
        case "WebFetch", "WebSearch": return "globe"
        case "Skill": return "wand.and.stars"
        default: return "wrench.and.screwdriver"
        }
    }
}

/// A long tool result in full, in a window of its own to scroll, search and copy from.
private struct FullResultSheet: View {
    let title: String
    let text: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(title).font(.headline)
                Text("\(text.count.formatted()) characters").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                }
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            // A text view copes with output far longer than a label would.
            TextEditor(text: .constant(text))
                .font(.system(.callout, design: .monospaced))
                .scrollContentBackground(.hidden)
                .padding(6)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 7))
                .overlay(RoundedRectangle(cornerRadius: 7).stroke(Color.primary.opacity(0.15)))
        }
        .padding(16)
        .frame(minWidth: 620, idealWidth: 760, minHeight: 420, idealHeight: 560)
    }
}
