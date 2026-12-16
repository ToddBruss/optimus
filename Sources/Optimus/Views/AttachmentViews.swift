import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Images waiting to be sent with the prompt being typed.
struct AttachmentStrip: View {
    @Binding var paths: [String]

    var body: some View {
        if !paths.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(paths, id: \.self) { path in
                        ZStack(alignment: .topTrailing) {
                            AttachmentThumbnail(path: path, height: 64)
                            Button {
                                paths.removeAll { $0 == path }
                                ImageAttachment.remove([path])
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .symbolRenderingMode(.palette)
                                    .foregroundStyle(.white, .black.opacity(0.65))
                            }
                            .buttonStyle(.plain)
                            .padding(3)
                            .help("Remove this image")
                        }
                    }
                }
                .padding(.vertical, 2)
            }
        }
    }
}

struct AttachmentThumbnail: View {
    let path: String
    var height: CGFloat

    var body: some View {
        Group {
            if let image = ImageAttachment.thumbnail(path) {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
            } else {
                Label("Image missing", systemImage: "photo")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(8)
            }
        }
        .frame(height: height)
        .clipShape(RoundedRectangle(cornerRadius: 7))
        .overlay(RoundedRectangle(cornerRadius: 7).stroke(Color.primary.opacity(0.15)))
    }
}

/// The paperclip: attach image files by picking them.
struct AttachImageButton: View {
    var onImages: ([String]) -> Void

    var body: some View {
        Button {
            let panel = NSOpenPanel()
            panel.allowedContentTypes = [.image]
            panel.allowsMultipleSelection = true
            panel.prompt = "Attach"
            guard panel.runModal() == .OK else { return }
            onImages(panel.urls.compactMap { ImageAttachment.save(file: $0) })
        } label: {
            Image(systemName: "paperclip")
        }
        .buttonStyle(.borderless)
        .help("Attach images. You can also paste a screenshot with ⌘V.")
    }
}

/// Lets ⌘V attach an image when the clipboard holds one and this composer has the keyboard.
/// Text fields only know how to paste text, so the keystroke is caught just ahead of them;
/// an ordinary text paste is left completely alone.
struct ImagePaste: ViewModifier {
    let isActive: Bool
    let onImages: ([String]) -> Void

    private final class State {
        var isActive = false
        var onImages: ([String]) -> Void = { _ in }
        var monitor: Any?
    }

    @SwiftUI.State private var state = State()

    func body(content: Content) -> some View {
        state.isActive = isActive
        state.onImages = onImages
        return content
            .onAppear {
                guard state.monitor == nil else { return }
                state.monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [state] event in
                    guard state.isActive,
                          event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
                          event.charactersIgnoringModifiers == "v",
                          ImageAttachment.clipboardHasImage() else { return event }
                    let paths = ImageAttachment.fromClipboard()
                    guard !paths.isEmpty else { return event }
                    state.onImages(paths)
                    return nil
                }
            }
            .onDisappear {
                if let monitor = state.monitor { NSEvent.removeMonitor(monitor) }
                state.monitor = nil
            }
    }
}

extension View {
    func pastesImages(when isActive: Bool, onImages: @escaping ([String]) -> Void) -> some View {
        modifier(ImagePaste(isActive: isActive, onImages: onImages))
    }
}
