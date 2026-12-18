import AppKit
import SwiftUI

// MARK: - Model

enum MarkdownBlock {
    case paragraph(String)
    case heading(level: Int, text: String)
    case code(String, language: String)
    case list([MarkdownListItem])
    case table(header: [String], alignments: [HorizontalAlignment], rows: [[String]])
    case quote(String)
    case rule
}

struct MarkdownListItem {
    var level: Int
    var marker: String
    var text: String
    /// nil for ordinary items; true/false for "- [x]" task items.
    var checked: Bool?
}

// MARK: - Parser

enum MarkdownParser {
    static func parse(_ source: String) -> [MarkdownBlock] {
        let lines = source.replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var blocks: [MarkdownBlock] = []
        var i = 0

        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed.isEmpty { i += 1; continue }

            if let fence = fenceMarker(trimmed) {
                let language = String(trimmed.dropFirst(fence.count)).trimmingCharacters(in: .whitespaces)
                var body: [String] = []
                i += 1
                while i < lines.count, !lines[i].trimmingCharacters(in: .whitespaces).hasPrefix(fence) {
                    body.append(lines[i])
                    i += 1
                }
                i += 1
                blocks.append(.code(body.joined(separator: "\n"), language: language))
                continue
            }

            if let heading = heading(trimmed) {
                blocks.append(.heading(level: heading.0, text: heading.1))
                i += 1
                continue
            }

            if isRule(trimmed) {
                blocks.append(.rule)
                i += 1
                continue
            }

            if trimmed.contains("|"), i + 1 < lines.count, let alignments = separator(lines[i + 1]) {
                let header = cells(trimmed)
                var rows: [[String]] = []
                i += 2
                while i < lines.count {
                    let row = lines[i].trimmingCharacters(in: .whitespaces)
                    guard !row.isEmpty, row.contains("|") else { break }
                    rows.append(cells(row))
                    i += 1
                }
                let columns = max(header.count, rows.map(\.count).max() ?? 0)
                func pad(_ row: [String]) -> [String] { row + Array(repeating: "", count: columns - row.count) }
                blocks.append(.table(
                    header: pad(header),
                    alignments: (0..<columns).map { $0 < alignments.count ? alignments[$0] : .leading },
                    rows: rows.map(pad)))
                continue
            }

            if trimmed.hasPrefix(">") {
                var body: [String] = []
                while i < lines.count {
                    let t = lines[i].trimmingCharacters(in: .whitespaces)
                    guard t.hasPrefix(">") else { break }
                    body.append(String(t.dropFirst()).trimmingCharacters(in: .whitespaces))
                    i += 1
                }
                blocks.append(.quote(body.joined(separator: "\n")))
                continue
            }

            if listItem(line) != nil {
                var raw: [(indent: Int, marker: String, text: String)] = []
                while i < lines.count {
                    if let item = listItem(lines[i]) {
                        raw.append(item)
                        i += 1
                    } else if lines[i].trimmingCharacters(in: .whitespaces).isEmpty {
                        // A blank line only stays inside the list if another item follows it.
                        guard i + 1 < lines.count, listItem(lines[i + 1]) != nil else { break }
                        i += 1
                    } else if indent(of: lines[i]) >= 2, !raw.isEmpty {
                        raw[raw.count - 1].text += "\n" + lines[i].trimmingCharacters(in: .whitespaces)
                        i += 1
                    } else {
                        break
                    }
                }
                let indents = Array(Set(raw.map(\.indent))).sorted()
                blocks.append(.list(raw.map { item in
                    var text = item.text
                    var checked: Bool?
                    for (prefix, value) in [("[ ] ", false), ("[x] ", true), ("[X] ", true)] where text.hasPrefix(prefix) {
                        checked = value
                        text = String(text.dropFirst(prefix.count))
                    }
                    return MarkdownListItem(level: indents.firstIndex(of: item.indent) ?? 0,
                                            marker: item.marker, text: text, checked: checked)
                }))
                continue
            }

            var body: [String] = []
            while i < lines.count {
                let t = lines[i].trimmingCharacters(in: .whitespaces)
                if t.isEmpty || fenceMarker(t) != nil || heading(t) != nil || isRule(t)
                    || t.hasPrefix(">") || listItem(lines[i]) != nil { break }
                if !body.isEmpty, t.contains("|"), i + 1 < lines.count, separator(lines[i + 1]) != nil { break }
                body.append(t)
                i += 1
            }
            blocks.append(.paragraph(body.joined(separator: "\n")))
        }
        return blocks
    }

    private static func fenceMarker(_ trimmed: String) -> String? {
        if trimmed.hasPrefix("```") { return "```" }
        if trimmed.hasPrefix("~~~") { return "~~~" }
        return nil
    }

    private static func heading(_ trimmed: String) -> (Int, String)? {
        let hashes = trimmed.prefix { $0 == "#" }.count
        guard (1...6).contains(hashes) else { return nil }
        let rest = trimmed.dropFirst(hashes)
        guard rest.first == " " else { return nil }
        var text = rest.trimmingCharacters(in: .whitespaces)
        while text.hasSuffix("#") { text.removeLast() }
        return (hashes, text.trimmingCharacters(in: .whitespaces))
    }

    private static func isRule(_ trimmed: String) -> Bool {
        let compact = trimmed.filter { $0 != " " }
        guard compact.count >= 3, let first = compact.first, "-*_".contains(first) else { return false }
        return compact.allSatisfy { $0 == first }
    }

    private static func indent(of line: String) -> Int {
        var count = 0
        for ch in line {
            if ch == " " { count += 1 } else if ch == "\t" { count += 4 } else { break }
        }
        return count
    }

    private static func listItem(_ line: String) -> (indent: Int, marker: String, text: String)? {
        let rest = line.drop { $0 == " " || $0 == "\t" }
        guard let first = rest.first else { return nil }
        if "-*+".contains(first) {
            let after = rest.dropFirst()
            guard after.first == " " else { return nil }
            return (indent(of: line), "•", after.trimmingCharacters(in: .whitespaces))
        }
        let digits = rest.prefix { $0.isASCII && $0.isNumber }
        guard !digits.isEmpty, digits.count <= 4 else { return nil }
        let after = rest.dropFirst(digits.count)
        guard let delimiter = after.first, delimiter == "." || delimiter == ")",
              after.dropFirst().first == " " else { return nil }
        return (indent(of: line), "\(digits).", after.dropFirst().trimmingCharacters(in: .whitespaces))
    }

    /// Splits a table row into cells, honouring escaped pipes and pipes inside code spans.
    private static func cells(_ row: String) -> [String] {
        var result: [String] = []
        var current = ""
        var inCode = false
        var escaped = false
        for ch in row {
            if escaped {
                current.append(ch)
                escaped = false
            } else if ch == "\\" {
                escaped = true
                current.append(ch)
            } else if ch == "`" {
                inCode.toggle()
                current.append(ch)
            } else if ch == "|" && !inCode {
                result.append(current)
                current = ""
            } else {
                current.append(ch)
            }
        }
        result.append(current)
        var trimmed = result.map {
            $0.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "\\|", with: "|")
        }
        if trimmed.first == "" { trimmed.removeFirst() }
        if trimmed.last == "" { trimmed.removeLast() }
        return trimmed
    }

    /// Recognises the `|---|:---:|` line under a table header and returns the column alignments.
    private static func separator(_ line: String) -> [HorizontalAlignment]? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.contains("-") else { return nil }
        let parts = cells(trimmed)
        guard !parts.isEmpty, trimmed.contains("|") || parts.count > 1 else { return nil }
        var alignments: [HorizontalAlignment] = []
        for part in parts {
            let dashes = part.filter { $0 == "-" }.count
            guard dashes >= 1, part.allSatisfy({ $0 == "-" || $0 == ":" }) else { return nil }
            if part.hasPrefix(":") && part.hasSuffix(":") {
                alignments.append(.center)
            } else if part.hasSuffix(":") {
                alignments.append(.trailing)
            } else {
                alignments.append(.leading)
            }
        }
        return alignments
    }
}

// MARK: - Views

/// Renders Claude's Markdown as formatted text: headings, lists, tables, quotes and code.
struct MarkdownText: View {
    let text: String

    var body: some View {
        let blocks = RenderCache.markdown(text)
        VStack(alignment: .leading, spacing: 12) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                view(for: block)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func view(for block: MarkdownBlock) -> some View {
        switch block {
        case .paragraph(let text):
            inline(text)

        case .heading(let level, let text):
            inline(text)
                .font(headingFont(level))
                .padding(.top, level <= 2 ? 6 : 2)

        case .code(let code, let language):
            CodeBlockView(code: code, language: language)

        case .list(let items):
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        marker(for: item)
                        inline(item.text)
                    }
                    .padding(.leading, CGFloat(item.level) * 20)
                }
            }

        case .table(let header, let alignments, let rows):
            MarkdownTable(header: header, alignments: alignments, rows: rows)

        case .quote(let text):
            HStack(spacing: 10) {
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(Color.secondary.opacity(0.5))
                    .frame(width: 3)
                inline(text).foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)

        case .rule:
            Divider().padding(.vertical, 2)
        }
    }

    @ViewBuilder
    private func marker(for item: MarkdownListItem) -> some View {
        if let checked = item.checked {
            Image(systemName: checked ? "checkmark.square.fill" : "square")
                .foregroundStyle(checked ? Color.accentColor : Color.secondary)
        } else if item.marker == "•" {
            Circle()
                .fill(item.level == 0 ? Color.primary.opacity(0.75) : Color.clear)
                .overlay(Circle().strokeBorder(Color.primary.opacity(0.75), lineWidth: item.level == 0 ? 0 : 1.3))
                .frame(width: 7, height: 7)
                .alignmentGuide(.firstTextBaseline) { $0[.bottom] + 1.5 }
                .frame(minWidth: 12)
        } else {
            Text(item.marker)
                .monospacedDigit()
                .fontWeight(.medium)
                .foregroundStyle(.primary.opacity(0.75))
                .frame(minWidth: 18, alignment: .trailing)
        }
    }

    private func inline(_ source: String) -> some View {
        InlineText(source: source)
            .lineSpacing(3)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func headingFont(_ level: Int) -> Font {
        switch level {
        case 1: return .title2.weight(.bold)
        case 2: return .title3.weight(.semibold)
        case 3: return .headline
        default: return .subheadline.weight(.semibold)
        }
    }
}

enum MarkdownInline {
    static func attributed(_ source: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        guard var result = try? AttributedString(markdown: source, options: options) else {
            return AttributedString(source)
        }
        // Give inline code a subtle chip so it stands apart from prose.
        for run in result.runs {
            if let intent = run.inlinePresentationIntent, intent.contains(.code) {
                result[run.range].backgroundColor = Color.primary.opacity(0.09)
            }
        }
        return result
    }

    /// The same text built run by run, with each link run tagged so its frame can be read back
    /// after layout. Nil when the text has no links, which is most of the time.
    static func linked(_ attributed: AttributedString) -> Text? {
        guard attributed.runs.contains(where: { $0.link != nil }) else { return nil }
        var result = Text(verbatim: "")
        for run in attributed.runs {
            var piece = Text(AttributedString(attributed[run.range]))
            if let url = run.link { piece = piece.customAttribute(LinkAttribute(url: url)) }
            result = Text("\(result)\(piece)")
        }
        return result
    }
}

private struct LinkAttribute: TextAttribute {
    let url: URL
}

/// One line of inline Markdown. Selectable text shows the I-beam over everything, links
/// included, so each link gets a region laid over it that shows the arrow and takes the click.
struct InlineText: View {
    let source: String
    @Environment(\.openURL) private var openURL

    private struct LinkRegion: Identifiable {
        let id: Int
        let rect: CGRect
        let url: URL
    }

    var body: some View {
        if let linked = RenderCache.linked(source) {
            linked.overlayPreferenceValue(Text.LayoutKey.self) { layouts in
                GeometryReader { proxy in
                    ForEach(regions(in: layouts, proxy: proxy)) { region in
                        Color.clear
                            .contentShape(Rectangle())
                            .frame(width: region.rect.width, height: region.rect.height)
                            .pointerStyle(.default)
                            .onTapGesture { openURL(region.url) }
                            .contextMenu {
                                Button("Open Link") { openURL(region.url) }
                                Button("Copy Link") {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(region.url.absoluteString, forType: .string)
                                }
                            }
                            .offset(x: region.rect.minX, y: region.rect.minY)
                    }
                }
            }
        } else {
            Text(RenderCache.inline(source))
        }
    }

    /// A link that wraps is several runs, one per line, so it gets a region for each.
    private func regions(in layouts: [Text.LayoutKey.AnchoredLayout], proxy: GeometryProxy) -> [LinkRegion] {
        var regions: [LinkRegion] = []
        for anchored in layouts {
            let origin = proxy[anchored.origin]
            for line in anchored.layout {
                for run in line {
                    guard let link = run[LinkAttribute.self] else { continue }
                    let rect = run.typographicBounds.rect.offsetBy(dx: origin.x, dy: origin.y)
                    regions.append(LinkRegion(id: regions.count, rect: rect, url: link.url))
                }
            }
        }
        return regions
    }
}

struct CodeBlockView: View {
    let code: String
    let language: String
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(language.isEmpty ? "code" : language)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(code, forType: .string)
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
                } label: {
                    Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                        .font(.caption2)
                }
                .buttonStyle(.borderless)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Color.primary.opacity(0.05))

            ScrollView(.horizontal, showsIndicators: false) {
                Text(RenderCache.highlight(code, mode: CodeHighlighter.mode(forLanguage: language)))
                    .font(.system(.callout, design: .monospaced))
                    .textSelection(.enabled)
                    .padding(10)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.05))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.primary.opacity(0.1)))
    }
}

struct MarkdownTable: View {
    let header: [String]
    let alignments: [HorizontalAlignment]
    let rows: [[String]]

    var body: some View {
        Grid(alignment: .topLeading, horizontalSpacing: 0, verticalSpacing: 0) {
            GridRow {
                ForEach(Array(header.enumerated()), id: \.offset) { column, text in
                    cell(text, column: column)
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
            }
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                Divider().gridCellUnsizedAxes(.horizontal)
                GridRow {
                    ForEach(Array(row.enumerated()), id: \.offset) { column, text in
                        cell(text, column: column).font(.callout)
                    }
                }
            }
        }
        .background(Color.primary.opacity(0.03))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.primary.opacity(0.12)))
        .fixedSize(horizontal: false, vertical: true)
    }

    private func cell(_ text: String, column: Int) -> some View {
        let alignment = column < alignments.count ? alignments[column] : .leading
        return InlineText(source: text)
            .textSelection(.enabled)
            .multilineTextAlignment(alignment == .trailing ? .trailing : alignment == .center ? .center : .leading)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .gridColumnAlignment(alignment)
    }
}
