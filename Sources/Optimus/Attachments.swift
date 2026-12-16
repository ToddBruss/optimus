import AppKit
import ImageIO
import UniformTypeIdentifiers

/// Images attached to a prompt. Each is copied into Optimus's own folder (scaled down if it is
/// very large) so it is still there when the transcript is reopened later.
enum ImageAttachment {
    static let maxPixels = 2000
    static let maxBytes = 4_000_000

    static var folder: URL {
        AppStore.supportFolder.appendingPathComponent("attachments")
    }

    /// True when a paste should attach an image rather than insert text: the clipboard holds image
    /// files, or image data with no plain text alongside (text copied from many apps carries a
    /// picture of itself, which must not hijack an ordinary paste).
    static func clipboardHasImage(_ pasteboard: NSPasteboard = .general) -> Bool {
        if !imageFiles(on: pasteboard).isEmpty { return true }
        let types = pasteboard.types ?? []
        return !types.contains(.string) && (types.contains(.png) || types.contains(.tiff))
    }

    static func fromClipboard(_ pasteboard: NSPasteboard = .general) -> [String] {
        let files = imageFiles(on: pasteboard)
        if !files.isEmpty { return files.compactMap { save(file: $0) } }
        for type in [NSPasteboard.PasteboardType.png, .tiff] {
            if let data = pasteboard.data(forType: type), let path = save(data: data) { return [path] }
        }
        return []
    }

    private static func imageFiles(on pasteboard: NSPasteboard) -> [URL] {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [
            .urlReadingFileURLsOnly: true,
            .urlReadingContentsConformToTypes: [UTType.image.identifier],
        ]
        return pasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL] ?? []
    }

    static func save(file url: URL) -> String? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return save(data: data)
    }

    /// Normalises the image to PNG (or JPEG when a PNG would be too large) and stores it.
    static func save(data: Data) -> String? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }

        func encode(_ type: UTType, quality: Double?) -> Data? {
            let output = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(output, type.identifier as CFString, 1, nil) else { return nil }
            let properties = quality.map { [kCGImageDestinationLossyCompressionQuality: $0] as CFDictionary }
            CGImageDestinationAddImage(destination, image, properties)
            return CGImageDestinationFinalize(destination) ? output as Data : nil
        }

        var encoded = encode(.png, quality: nil)
        var ext = "png"
        if (encoded?.count ?? .max) > maxBytes, let jpeg = encode(.jpeg, quality: 0.8) {
            encoded = jpeg
            ext = "jpg"
        }
        guard let encoded else { return nil }
        let url = folder.appendingPathComponent("\(UUID().uuidString).\(ext)")
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try encoded.write(to: url)
            return url.path
        } catch {
            return nil
        }
    }

    static func remove(_ paths: [String]) {
        for path in paths where path.hasPrefix(folder.path) {
            try? FileManager.default.removeItem(atPath: path)
        }
    }

    /// One line of Claude Code's `stream-json` input: the prompt text followed by its images.
    static func inputLine(text: String, images: [String]) -> String? {
        var content: [[String: Any]] = [["type": "text", "text": text]]
        for path in images {
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { continue }
            content.append([
                "type": "image",
                "source": [
                    "type": "base64",
                    "media_type": path.hasSuffix(".jpg") ? "image/jpeg" : "image/png",
                    "data": data.base64EncodedString(),
                ],
            ])
        }
        let message: [String: Any] = ["type": "user", "message": ["role": "user", "content": content]]
        guard let json = try? JSONSerialization.data(withJSONObject: message) else { return nil }
        return String(decoding: json, as: UTF8.self) + "\n"
    }

    private static let thumbnails = NSCache<NSString, NSImage>()

    static func thumbnail(_ path: String) -> NSImage? {
        if let hit = thumbnails.object(forKey: path as NSString) { return hit }
        guard let image = NSImage(contentsOfFile: path) else { return nil }
        thumbnails.setObject(image, forKey: path as NSString)
        return image
    }
}
