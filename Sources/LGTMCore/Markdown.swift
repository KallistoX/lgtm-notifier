import Foundation

/// A piece of the summary. Its text is still Markdown, but only with bold, links and inline code.
public indirect enum Block: Hashable, Sendable {
    public enum Marker: Hashable, Sendable { case dash, number(Int), checkbox(Checkbox) }

    /// The only words that do not come from the text itself: for a collapsible part without a title and for the link to an image.
    public struct Words: Sendable {
        let more: String, image: String
        public init(more: String, image: String) { self.more = more; self.image = image }
    }

    case heading(String, level: Int)
    case paragraph(String)
    case item(String, depth: Int, Marker)
    case quote([Block])
    case table(header: [String], rows: [[String]])
    case code(String)
    case rule
    case details(String, [Block])

    /// As much Markdown as the text of pull requests needs, plus collapsible parts and a little HTML. Nothing is loaded from the network.
    public static func parse(_ text: String, _ words: Words) -> [Block] {
        let shown = ShownText(text)
        var reader = BlockReader(lines: shown.lines, words: words, shown: shown)
        var everything: [Block] = []
        // A surplus </details> ends the reader, not the text.
        while !reader.atEnd { everything += reader.blocks(depth: 0) }
        return everything
    }
}

/// A checkbox in a text.
public struct Checkbox: Hashable, Sendable {
    public let done: Bool
    /// Where the character between the brackets is in the text that was given to `Block.parse`, in bytes.
    let place: Int

    /// The same text, only with this checkbox changed. Everything else stays byte by byte, also what the app does not show: Renovate recognizes its checkboxes
    /// by the comment behind them. `nil`: The app shows no such checkbox there.
    func toggled(in text: String) -> String? {
        guard Block.parse(text, .init(more: "", image: "")).checkboxes.contains(self) else { return nil }
        var bytes = Array(text.utf8)
        bytes[place] = UInt8(ascii: done ? " " : "x")
        return String(decoding: bytes, as: UTF8.self)
    }
}

public extension [Block] {
    /// All of them from top to bottom, also in quotes and in collapsible parts.
    var checkboxes: [Checkbox] {
        flatMap { b -> [Checkbox] in
            switch b {
            case .item(_, _, .checkbox(let c)): [c]
            case .quote(let inner), .details(_, let inner): inner.checkboxes
            default: []
            }
        }
    }
}

/// A text without comments and with simple line ends. Still knows where everything was before.
private struct ShownText {
    private let text: String
    /// From this byte in `text` on, so many are missing in front of it.
    private var gaps: [(from: Int, missing: Int)] = []

    init(_ original: String) {
        let all = Array(original.utf8)
        var kept: [UInt8] = [], i = 0, closes = true
        kept.reserveCapacity(all.count)
        func isShown(_ s: StaticString, at i: Int) -> Bool {
            i + s.utf8CodeUnitCount <= all.count && (0..<s.utf8CodeUnitCount).allSatisfy { all[i + $0] == s.utf8Start[$0] }
        }
        while i < all.count {
            if isShown("\r\n", at: i) { i += 1; gaps.append((kept.count, i - kept.count)) }
            else if closes, isShown("<!--", at: i) {
                var end = i + 4
                while end < all.count, !isShown("-->", at: end) { end += 1 }
                // Without an end it is text, and then no later one has an end either.
                closes = end < all.count
                if closes { i = end + 3; gaps.append((kept.count, i - kept.count)); continue }
            }
            kept.append(all[i])
            i += 1
        }
        text = String(decoding: kept, as: UTF8.self)
    }

    /// Parts of the same string, so that `place` knows them. A copy would not do.
    var lines: [Substring] { text.utf8.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false).map { Substring($0) } }

    /// In bytes of the original.
    func place(_ i: String.Index) -> Int {
        let n = text.utf8.distance(from: text.startIndex, to: i)
        var low = 0, high = gaps.count
        while low < high { let middle = (low + high) / 2; if gaps[middle].from <= n { low = middle + 1 } else { high = middle } }
        return n + (low == 0 ? 0 : gaps[low - 1].missing)
    }
}

private extension Substring {
    /// Like `trimmingCharacters(in: .whitespaces)`, but still a part of the same string.
    var trimmed: Substring {
        func isShown(_ u: Unicode.Scalar) -> Bool { !CharacterSet.whitespaces.contains(u) }
        guard let a = unicodeScalars.firstIndex(where: isShown), let b = unicodeScalars.lastIndex(where: isShown) else { return self[endIndex...] }
        return self[a..<unicodeScalars.index(after: b)]
    }
}

private struct BlockReader {
    /// Nobody nests deeper on purpose.
    static let maxDepth = 12
    var lines: [Substring]
    let words: Block.Words
    let shown: ShownText
    var i = 0
    var atEnd: Bool { i >= lines.count }

    init(lines: [Substring], words: Block.Words, shown: ShownText) { self.lines = lines; self.words = words; self.shown = shown }
    private func clean(_ s: String) -> String { InlineText.clean(s, image: words.image) }

    mutating func blocks(depth: Int) -> [Block] {
        var result: [Block] = [], paragraph: [Substring] = [], indents: [Int] = []
        func finish() {
            let t = clean(paragraph.joined(separator: "\n"))
            if !t.isEmpty { result.append(.paragraph(t)) }
            paragraph = []
        }
        while !atEnd {
            let raw = lines[i], t = raw.trimmed
            i += 1
            if t.isEmpty { finish(); continue }
            if t.hasPrefix("</details") {
                finish()
                putBack(after: ">", in: t)
                return result
            }
            if t.hasPrefix("<details") {
                finish(); indents = []
                putBack(after: ">", in: t)
                let title = summary()
                if depth < Self.maxDepth { result.append(.details(title, blocks(depth: depth + 1))) }
                else { result.append(.paragraph(title)) }
                continue
            }
            // If the end is in the middle of a line, it gets another turn as a line of its own.
            if let r = t.firstRange(of: "</details"), !t.contains("`") {
                lines[i - 1] = t[r.lowerBound...]
                i -= 1
                paragraph.append(t[..<r.lowerBound])
                continue
            }
            if let fence = ["```", "~~~"].first(where: t.hasPrefix), !t.dropFirst(3).contains(fence.first!) || t.allSatisfy({ $0 == fence.first }) {
                finish()
                let length = t.prefix { $0 == fence.first }.count, margin = raw.prefix { $0 == " " }.count
                var code: [String] = []
                while !atEnd {
                    let z = lines[i], k = z.trimmed
                    i += 1
                    if k.count >= length, k.allSatisfy({ $0 == fence.first }) { break }
                    code.append(String(z.dropFirst(min(margin, z.prefix { $0 == " " }.count))))
                }
                result.append(.code(code.joined(separator: "\n")))
                continue
            }
            if t.hasPrefix(">") {
                finish(); indents = []
                var inner = [unquoted(t)]
                while !atEnd, case let z = lines[i].trimmed, z.hasPrefix(">") { inner.append(unquoted(z)); i += 1 }
                // The only line that is no part of the text any more. A checkbox never starts like this.
                if let m = inner[0].wholeMatch(of: /\[!([A-Za-z]+)\]\s*/) { inner[0] = "**\(m.1.capitalized)**" }
                var reader = BlockReader(lines: inner, words: words, shown: shown)
                if depth < Self.maxDepth { result.append(.quote(reader.blocks(depth: depth + 1))) }
                else { result.append(.paragraph(clean(inner.joined(separator: "\n")))) }
                continue
            }
            if t.hasPrefix("|"), !atEnd, let k = MarkdownTable.header(String(t), String(lines[i])) {
                finish(); indents = []
                i += 1
                var remaining: [[String]] = []
                while !atEnd, case let z = lines[i].trimmed, z.hasPrefix("|") {
                    let f = MarkdownTable.fields(String(z)).map(clean)
                    remaining.append(k.indices.map { $0 < f.count ? f[$0] : "" })
                    i += 1
                }
                result.append(.table(header: k.map(clean), rows: remaining))
                continue
            }
            if let m = t.prefixMatch(of: /(#{1,6})(?:\s+|$)/) {
                finish(); indents = []
                let title = t[m.range.upperBound...].replacing(/\s+#+$/, with: "")
                result.append(.heading(clean(String(title)), level: m.1.count))
                continue
            }
            if t.wholeMatch(of: /(?:-\s*){3,}|(?:\*\s*){3,}|(?:_\s*){3,}/) != nil {
                finish(); indents = []
                result.append(.rule)
                continue
            }
            let indent = raw.prefix { $0 == " " || $0 == "\t" }.reduce(0) { $0 + ($1 == "\t" ? 4 : 1) }
            if let m = t.prefixMatch(of: /(?:[-*+]|(\d{1,9})[.)])\s+(?:\[([ xX])\]\s+)?/) {
                finish()
                while let l = indents.last, l > indent { indents.removeLast() }
                if indents.last != indent { indents.append(indent) }
                var text = [t[m.range.upperBound...]]
                // Indented and not an item of its own: still belongs to it.
                while !atEnd, lines[i].prefix(while: { $0 == " " }).count > indent, !Self.startsBlock(lines[i]) {
                    text.append(lines[i].trimmed); i += 1
                }
                let marker: Block.Marker = m.2.map { .checkbox(Checkbox(done: $0 != " ", place: shown.place($0.startIndex))) } ?? m.1.flatMap { Int($0) }.map { .number($0) } ?? .dash
                result.append(.item(clean(text.joined(separator: "\n")), depth: min(indents.count - 1, 6), marker))
                continue
            }
            if paragraph.isEmpty, indent == 0 { indents = [] }
            paragraph.append(t)
        }
        finish()
        return result
    }

    /// Does something of its own start here, so it is not a continuation?
    private static func startsBlock(_ line: Substring) -> Bool {
        let t = line.trimmed
        return t.isEmpty || t.prefixMatch(of: /[-*+]\s|\d{1,9}[.)]\s|```|~~~|>|<\/?details/) != nil
    }

    private func unquoted(_ t: Substring) -> Substring { t.dropFirst(t.hasPrefix("> ") ? 2 : 1) }

    /// Puts the rest of the line after the first `character` back as the next line.
    private mutating func putBack(after character: Character, in t: Substring) {
        guard let e = t.firstIndex(of: character), case let remaining = t[t.index(after: e)...], !remaining.allSatisfy(\.isWhitespace) else { return }
        i -= 1
        lines[i] = remaining
    }

    /// Reads `<summary>…</summary>` if it comes next.
    private mutating func summary() -> String {
        while !atEnd, lines[i].allSatisfy(\.isWhitespace) { i += 1 }
        guard !atEnd, lines[i].trimmed.hasPrefix("<summary") else { return words.more }
        var k = ""
        for _ in 0..<8 where !atEnd {
            let line = lines[i].trimmed, end = line.firstRange(of: "</summary>")
            k += (k.isEmpty ? "" : " ") + line[..<(end?.lowerBound ?? line.endIndex)]
            i += 1
            if let end { putBack(after: ">", in: line[end.lowerBound...]); break }
        }
        let title = k.replacing(/<[^>]*>/, with: "").replacing("&#8203;", with: "").trimmingCharacters(in: .whitespaces)
        return title.isEmpty ? words.more : title
    }
}

/// Text within a line: HTML becomes Markdown or is dropped, images become links. Code stays as it is.
enum InlineText {
    private static func re(_ pattern: String) -> NSRegularExpression { try! NSRegularExpression(pattern: pattern, options: .caseInsensitive) }
    private static let code = re("(?<!`)(`{1,3})(?!`)[^`]+\\1(?!`)")
    /// An image that is itself a link.
    private static let badge = re(#"\[!\[[^\[\]]*\]\([^()\s]*\)\]\([^()\s]*\)"#)
    private static let imageWithName = re(#"!\[([^\[\]]+)\]\(([^()\s]+)[^()]*\)"#)
    private static let imageWithoutName = re(#"!\[\]\(([^()\s]+)[^()]*\)"#)
    private static let rules: [(NSRegularExpression, String)] = [
        (re(#"<a\s[^<>]*?href="([^"<>\s]*)"[^<>]*>([^<>]*)</a>"#), "[$2]($1)"),
        (re(#"<br\s*/?>"#), "\n"),
        (re(#"</?(?:b|strong)>"#), "**"),
        (re(#"</?(?:i|em)>"#), "*"),
        (re(#"</?(?:code|kbd)>"#), "`"),
        (re(#"</?[a-z][a-z0-9-]*(?:\s[^<>]*)?/?>"#), ""),
    ]

    static func clean(_ s: String, image: String) -> String {
        guard s.contains(where: { "<!&\u{200B}".contains($0) }) else { return s.trimmingCharacters(in: .whitespacesAndNewlines) }
        let ns = s as NSString
        var result = "", start = 0
        for m in code.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
            result += replaced(ns.substring(with: NSRange(location: start, length: m.range.location - start)), image) + ns.substring(with: m.range)
            start = m.range.location + m.range.length
        }
        return (result + replaced(ns.substring(from: start), image)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func replaced(_ s: String, _ image: String) -> String {
        var t = s.replacingOccurrences(of: "&#8203;", with: "").replacingOccurrences(of: "\u{200B}", with: "")
        let images = [(badge, ""), (imageWithName, "[\(image): $1]($2)"), (imageWithoutName, "[\(image)]($1)")]
        for (r, new) in images + rules { t = r.stringByReplacingMatches(in: t, range: NSRange(location: 0, length: (t as NSString).length), withTemplate: new) }
        return t
    }
}
