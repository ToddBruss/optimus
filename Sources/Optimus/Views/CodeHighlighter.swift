import AppKit
import SwiftUI

/// Light, language-agnostic syntax colouring. It aims to be quietly helpful rather than exact:
/// a handful of muted colours for the things that matter when skimming code.
enum CodeHighlighter {
    enum Token { case plain, keyword, string, number, comment, type, attribute, key, gutter }

    enum Mode {
        /// Source code: everything is coloured.
        case code
        /// Command output and other free text: only quoted strings, numbers and the line gutter.
        case output
    }

    static let codeExtensions: Set<String> = [
        "kt", "kts", "swift", "java", "py", "js", "jsx", "ts", "tsx", "go", "rs", "c", "h", "cc", "cpp",
        "hpp", "m", "mm", "rb", "php", "cs", "scala", "sh", "bash", "zsh", "json", "yml", "yaml", "toml",
        "gradle", "sql", "css", "scss", "dart", "lua", "pl", "r",
    ]

    private static let proseLanguages: Set<String> = [
        "", "text", "txt", "plaintext", "plain", "markdown", "md", "console", "output", "log",
    ]

    static func mode(forLanguage language: String) -> Mode {
        proseLanguages.contains(language.lowercased()) ? .output : .code
    }

    static func mode(forPath path: String) -> Mode {
        codeExtensions.contains((path as NSString).pathExtension.lowercased()) ? .code : .output
    }

    private static let keywords: Set<String> = [
        "abstract", "as", "async", "await", "break", "case", "catch", "class", "companion", "const",
        "continue", "data", "def", "default", "defer", "do", "elif", "else", "enum", "export", "extends",
        "extension", "false", "False", "final", "finally", "fn", "for", "from", "fun", "func", "function",
        "guard", "if", "implements", "import", "in", "init", "interface", "internal", "is", "lateinit",
        "let", "match", "mut", "new", "nil", "None", "null", "object", "open", "override", "package",
        "private", "protected", "protocol", "pub", "public", "return", "sealed", "self", "static",
        "struct", "super", "suspend", "switch", "this", "throw", "throws", "true", "True", "try", "type",
        "typealias", "use", "val", "var", "void", "when", "where", "while", "with", "yield",
    ]

    static func highlight(_ source: String, mode: Mode, gutter: Bool = false) -> AttributedString {
        var result = AttributedString()
        for (text, token) in tokenize(source, mode: mode, gutter: gutter) {
            var piece = AttributedString(text)
            if let color = color(for: token) { piece.foregroundColor = color }
            result += piece
        }
        return result
    }

    // MARK: - Scanner

    static func tokenize(_ source: String, mode: Mode, gutter: Bool) -> [(String, Token)] {
        let chars = Array(source)
        let count = chars.count
        var tokens: [(String, Token)] = []
        var plain = ""
        var i = 0
        var lineStart = true
        let full = mode == .code

        func emit(_ text: String, _ token: Token) {
            if !plain.isEmpty { tokens.append((plain, .plain)); plain = "" }
            tokens.append((text, token))
        }
        func isWord(_ c: Character) -> Bool { c.isLetter || c.isNumber || c == "_" }
        func endOfLine(from start: Int) -> Int {
            var j = start
            while j < count, chars[j] != "\n" { j += 1 }
            return j
        }

        while i < count {
            let c = chars[i]

            if lineStart {
                lineStart = false
                if gutter {
                    // "   42<tab>code" or "42→code", as printed by file-reading tools.
                    var j = i
                    while j < count, chars[j] == " " { j += 1 }
                    let digits = j
                    while j < count, chars[j].isASCII, chars[j].isNumber { j += 1 }
                    if j > digits, j < count, chars[j] == "\t" || chars[j] == "→" {
                        emit(String(chars[i...j]), .gutter)
                        i = j + 1
                        continue
                    }
                }
            }

            if c == "\n" {
                plain.append(c)
                lineStart = true
                i += 1
                continue
            }

            let previous: Character? = i > 0 ? chars[i - 1] : nil
            let next: Character? = i + 1 < count ? chars[i + 1] : nil

            if full {
                if c == "/", next == "/", previous != ":" {
                    let end = endOfLine(from: i)
                    emit(String(chars[i..<end]), .comment)
                    i = end
                    continue
                }
                if c == "/", next == "*" {
                    var j = i + 2
                    while j + 1 < count, !(chars[j] == "*" && chars[j + 1] == "/") { j += 1 }
                    let end = min(count, j + 2)
                    emit(String(chars[i..<end]), .comment)
                    i = end
                    continue
                }
                if c == "#", previous == nil || previous!.isWhitespace, next == " " || next == "!" {
                    let end = endOfLine(from: i)
                    emit(String(chars[i..<end]), .comment)
                    i = end
                    continue
                }
                if c == "@", let next, next.isLetter {
                    var j = i + 1
                    while j < count, isWord(chars[j]) { j += 1 }
                    emit(String(chars[i..<j]), .attribute)
                    i = j
                    continue
                }
            }

            if c == "\"" {
                // Triple-quoted strings may span lines; ordinary ones must close on the same line.
                if next == "\"", i + 2 < count, chars[i + 2] == "\"" {
                    var j = i + 3
                    while j + 2 < count, !(chars[j] == "\"" && chars[j + 1] == "\"" && chars[j + 2] == "\"") { j += 1 }
                    let end = min(count, j + 3)
                    emit(String(chars[i..<end]), .string)
                    i = end
                    continue
                }
                var j = i + 1
                var closed = false
                while j < count, chars[j] != "\n" {
                    if chars[j] == "\\" { j += 2; continue }
                    if chars[j] == "\"" { closed = true; break }
                    j += 1
                }
                if closed {
                    var k = j + 1
                    while k < count, chars[k] == " " { k += 1 }
                    let isKey = full && k < count && chars[k] == ":"
                    emit(String(chars[i...j]), isKey ? .key : .string)
                    i = j + 1
                    continue
                }
            }

            if full, c == "'", previous == nil || !isWord(previous!) {
                var j = i + 1
                var closed = false
                while j < count, chars[j] != "\n", j - i < 120 {
                    if chars[j] == "\\" { j += 2; continue }
                    if chars[j] == "'" { closed = true; break }
                    j += 1
                }
                if closed, j + 1 >= count || !chars[j + 1].isLetter {
                    emit(String(chars[i...j]), .string)
                    i = j + 1
                    continue
                }
            }

            if c.isASCII, c.isNumber, previous == nil || !isWord(previous!) {
                var j = i + 1
                while j < count {
                    let d = chars[j]
                    if d.isASCII, d.isNumber || d.isLetter || d == "_" { j += 1; continue }
                    if d == ".", j + 1 < count, chars[j + 1].isASCII, chars[j + 1].isNumber { j += 1; continue }
                    break
                }
                emit(String(chars[i..<j]), .number)
                i = j
                continue
            }

            if c.isLetter || c == "_" {
                var j = i + 1
                while j < count, isWord(chars[j]) { j += 1 }
                let word = String(chars[i..<j])
                if full, keywords.contains(word) {
                    emit(word, .keyword)
                } else if full, c.isUppercase, word.count > 1, word.contains(where: \.isLowercase) {
                    emit(word, .type)
                } else {
                    plain += word
                }
                i = j
                continue
            }

            plain.append(c)
            i += 1
        }
        if !plain.isEmpty { tokens.append((plain, .plain)) }
        return tokens
    }

    // MARK: - Palette

    private static func dynamic(light: UInt32, dark: UInt32) -> Color {
        func make(_ hex: UInt32) -> NSColor {
            NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                    blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        }
        return Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .vibrantDark]) != nil ? make(dark) : make(light)
        })
    }

    private static let palette: [Token: Color] = [
        .keyword: dynamic(light: 0x7C4DBC, dark: 0xC3A6F0),
        .string: dynamic(light: 0x2D7D46, dark: 0xA5CF98),
        .number: dynamic(light: 0xA9601A, dark: 0xE3B37C),
        .type: dynamic(light: 0x1F7092, dark: 0x8CC6DC),
        .attribute: dynamic(light: 0x8A6A12, dark: 0xD9C386),
        .key: dynamic(light: 0x2B5FA8, dark: 0x9DB8EC),
        .comment: dynamic(light: 0x8A8F98, dark: 0x7F858F),
        .gutter: dynamic(light: 0xA9ADB5, dark: 0x666B74),
    ]

    private static func color(for token: Token) -> Color? { palette[token] }
}
