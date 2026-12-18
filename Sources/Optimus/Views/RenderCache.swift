import Foundation
import SwiftUI

/// Parsed Markdown and coloured code are remembered by content. The transcript is redrawn every
/// time a running task reports progress, and without this each redraw would re-parse every row.
enum RenderCache {
    private final class Box<T> {
        let value: T
        init(_ value: T) { self.value = value }
    }

    private static let blocks: NSCache<NSString, Box<[MarkdownBlock]>> = {
        let cache = NSCache<NSString, Box<[MarkdownBlock]>>()
        cache.countLimit = 600
        return cache
    }()

    private static let attributed: NSCache<NSString, Box<AttributedString>> = {
        let cache = NSCache<NSString, Box<AttributedString>>()
        cache.countLimit = 3000
        return cache
    }()

    private static let linkedText: NSCache<NSString, Box<Text?>> = {
        let cache = NSCache<NSString, Box<Text?>>()
        cache.countLimit = 3000
        return cache
    }()

    static func markdown(_ text: String) -> [MarkdownBlock] {
        let key = text as NSString
        if let hit = blocks.object(forKey: key) { return hit.value }
        let parsed = MarkdownParser.parse(text)
        blocks.setObject(Box(parsed), forKey: key)
        return parsed
    }

    static func inline(_ source: String) -> AttributedString {
        let key = ("i|" + source) as NSString
        if let hit = attributed.object(forKey: key) { return hit.value }
        let value = MarkdownInline.attributed(source)
        attributed.setObject(Box(value), forKey: key)
        return value
    }

    /// The link-tagged form of `inline`, or nil when the text has no links.
    static func linked(_ source: String) -> Text? {
        let key = source as NSString
        if let hit = linkedText.object(forKey: key) { return hit.value }
        let value = MarkdownInline.linked(inline(source))
        linkedText.setObject(Box(value), forKey: key)
        return value
    }

    static func highlight(_ source: String, mode: CodeHighlighter.Mode, gutter: Bool = false) -> AttributedString {
        let key = ("\(mode == .code ? "c" : "o")\(gutter ? "g" : "n")|" + source) as NSString
        if let hit = attributed.object(forKey: key) { return hit.value }
        let value = CodeHighlighter.highlight(source, mode: mode, gutter: gutter)
        attributed.setObject(Box(value), forKey: key)
        return value
    }
}
