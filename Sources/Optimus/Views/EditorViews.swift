import AppKit
import SwiftUI

/// A plain monospaced editor. Smart quotes and dashes are off so JSON and YAML stay valid.
struct CodeEditor: NSViewRepresentable {
    @Binding var text: String

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        guard let view = scroll.documentView as? NSTextView else { return scroll }
        view.delegate = context.coordinator
        view.font = .monospacedSystemFont(ofSize: 12.5, weight: .regular)
        view.isRichText = false
        view.allowsUndo = true
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.isAutomaticSpellingCorrectionEnabled = false
        view.isContinuousSpellCheckingEnabled = false
        view.textContainerInset = NSSize(width: 10, height: 12)
        view.string = text
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let view = scroll.documentView as? NSTextView, view.string != text else { return }
        view.string = text
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: CodeEditor
        init(_ parent: CodeEditor) { self.parent = parent }

        func textDidChange(_ notification: Notification) {
            guard let view = notification.object as? NSTextView else { return }
            parent.text = view.string
        }
    }
}

/// Unsaved edits, kept per file so switching between files never throws work away.
@MainActor
final class DraftStore: ObservableObject {
    static let shared = DraftStore()
    @Published var drafts: [String: String] = [:]
}

struct FileEditor: View {
    let url: URL
    var starter = ""
    var onSaved: () -> Void = {}

    @ObservedObject private var drafts = DraftStore.shared
    @State private var saved = ""
    @State private var exists = false
    @State private var message: String?

    private var isJSON: Bool { url.pathExtension == "json" }
    private var key: String { url.path }
    private var isDirty: Bool { drafts.drafts[key] != nil }

    private var text: Binding<String> {
        Binding(
            get: { drafts.drafts[key] ?? saved },
            set: { drafts.drafts[key] = ($0 == saved && exists) ? nil : $0 }
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 1) {
                    Text((url.path as NSString).abbreviatingWithTildeInPath)
                        .font(.callout)
                        .lineLimit(1)
                        .truncationMode(.head)
                    Text(status)
                        .font(.caption)
                        .foregroundStyle(message == nil ? Color.secondary : Color.red)
                        .lineLimit(2)
                }
                Spacer()
                if isDirty && exists {
                    Button("Revert") {
                        drafts.drafts[key] = nil
                        message = nil
                    }
                }
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([exists ? url : url.deletingLastPathComponent()])
                } label: {
                    Image(systemName: "folder")
                }
                .help("Show in Finder")
                Button(exists ? "Save" : "Create", action: save)
                    .keyboardShortcut("s")
                    .buttonStyle(.borderedProminent)
                    .disabled(!isDirty)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            Divider()
            CodeEditor(text: text)
        }
        .task(id: url) { load() }
    }

    private var status: String {
        if let message { return message }
        if !exists { return "Not created yet — this is a starting point" }
        return isDirty ? "Edited" : "Saved"
    }

    private func load() {
        message = nil
        if let contents = try? String(contentsOf: url, encoding: .utf8) {
            saved = contents
            exists = true
        } else {
            saved = ""
            exists = false
            if drafts.drafts[key] == nil { drafts.drafts[key] = starter }
        }
    }

    private func save() {
        let contents = drafts.drafts[key] ?? saved
        if isJSON {
            do {
                _ = try JSONSerialization.jsonObject(with: Data(contents.utf8))
            } catch {
                message = "Not saved — this isn't valid JSON: \(error.localizedDescription)"
                return
            }
        }
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try contents.write(to: url, atomically: true, encoding: .utf8)
            saved = contents
            exists = true
            drafts.drafts[key] = nil
            message = nil
            onSaved()
        } catch {
            message = "Not saved — \(error.localizedDescription)"
        }
    }
}

struct ScopePicker: View {
    @EnvironmentObject var store: AppStore
    @Binding var scope: LibraryScope

    var body: some View {
        Picker("Scope", selection: $scope) {
            Label("All projects (~/.claude)", systemImage: "globe").tag(LibraryScope.user)
            let projects = store.sortedProjects.filter { !$0.isGlobal }
            if !projects.isEmpty {
                Divider()
                ForEach(projects) { project in
                    Label(project.name, systemImage: "folder").tag(LibraryScope.project(project.id))
                }
            }
        }
        .labelsHidden()
    }
}
