import Foundation

/// A piece of the summary. Its text is still Markdown, but only with bold, links and inline code.
public indirect enum Block: Hashable, Sendable {
    public enum Marker: Hashable, Sendable { case dash, number(Int), checkbox(Bool) }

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
        let clean = text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "<!--[\\s\\S]*?-->", with: "", options: .regularExpression)
        var reader = BlockReader(lines: clean.components(separatedBy: "\n"), words: words)
        var everything: [Block] = []
        // A surplus </details> ends the reader, not the text.
        while !reader.atEnd { everything += reader.blocks(depth: 0) }
        return everything
    }
}

private struct BlockReader {
    /// Nobody nests deeper on purpose.
    static let maxDepth = 12
    var lines: [String]
    let words: Block.Words
    var i = 0
    var atEnd: Bool { i >= lines.count }

    init(lines: [String], words: Block.Words) { self.lines = lines; self.words = words }
    private func clean(_ s: String) -> String { InlineText.clean(s, image: words.image) }

    mutating func blocks(depth: Int) -> [Block] {
        var result: [Block] = [], paragraph: [String] = [], indents: [Int] = []
        func finish() {
            let t = clean(paragraph.joined(separator: "\n"))
            if !t.isEmpty { result.append(.paragraph(t)) }
            paragraph = []
        }
        while !atEnd {
            let raw = lines[i], t = raw.trimmingCharacters(in: .whitespaces)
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
            if let r = t.range(of: "</details"), !t.contains("`") {
                lines[i - 1] = String(t[r.lowerBound...])
                i -= 1
                paragraph.append(String(t[..<r.lowerBound]))
                continue
            }
            if let fence = ["```", "~~~"].first(where: t.hasPrefix), !t.dropFirst(3).contains(fence.first!) || t.allSatisfy({ $0 == fence.first }) {
                finish()
                let length = t.prefix { $0 == fence.first }.count, margin = raw.prefix { $0 == " " }.count
                var code: [String] = []
                while !atEnd {
                    let z = lines[i], k = z.trimmingCharacters(in: .whitespaces)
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
                while !atEnd, case let z = lines[i].trimmingCharacters(in: .whitespaces), z.hasPrefix(">") { inner.append(unquoted(z)); i += 1 }
                if let m = inner[0].wholeMatch(of: /\[!([A-Za-z]+)\]\s*/) { inner[0] = "**\(m.1.capitalized)**" }
                var reader = BlockReader(lines: inner, words: words)
                if depth < Self.maxDepth { result.append(.quote(reader.blocks(depth: depth + 1))) }
                else { result.append(.paragraph(clean(inner.joined(separator: "\n")))) }
                continue
            }
            if t.hasPrefix("|"), !atEnd, let k = MarkdownTable.header(t, lines[i]) {
                finish(); indents = []
                i += 1
                var remaining: [[String]] = []
                while !atEnd, case let z = lines[i].trimmingCharacters(in: .whitespaces), z.hasPrefix("|") {
                    let f = MarkdownTable.fields(z).map(clean)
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
                var text = [String(t[m.range.upperBound...])]
                // Indented and not an item of its own: still belongs to it.
                while !atEnd, lines[i].prefix(while: { $0 == " " }).count > indent, !Self.startsBlock(lines[i]) {
                    text.append(lines[i].trimmingCharacters(in: .whitespaces)); i += 1
                }
                let marker: Block.Marker = m.2.map { .checkbox($0 != " ") } ?? m.1.flatMap { Int($0) }.map { .number($0) } ?? .dash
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
    private static func startsBlock(_ line: String) -> Bool {
        let t = line.trimmingCharacters(in: .whitespaces)
        return t.isEmpty || t.prefixMatch(of: /[-*+]\s|\d{1,9}[.)]\s|```|~~~|>|<\/?details/) != nil
    }

    private func unquoted(_ t: String) -> String { String(t.dropFirst(t.hasPrefix("> ") ? 2 : 1)) }

    /// Puts the rest of the line after the first `character` back as the next line.
    private mutating func putBack(after character: Character, in t: String) {
        guard let e = t.firstIndex(of: character), case let remaining = t[t.index(after: e)...], !remaining.allSatisfy(\.isWhitespace) else { return }
        i -= 1
        lines[i] = String(remaining)
    }

    /// Reads `<summary>…</summary>` if it comes next.
    private mutating func summary() -> String {
        while !atEnd, lines[i].allSatisfy(\.isWhitespace) { i += 1 }
        guard !atEnd, lines[i].trimmingCharacters(in: .whitespaces).hasPrefix("<summary") else { return words.more }
        var k = ""
        for _ in 0..<8 where !atEnd {
            k += (k.isEmpty ? "" : " ") + lines[i].trimmingCharacters(in: .whitespaces)
            i += 1
            if k.contains("</summary>") { break }
        }
        if let e = k.range(of: "</summary>") {
            putBack(after: ">", in: String(k[k.index(before: e.upperBound)...]))
            k = String(k[..<e.lowerBound])
        }
        let title = k.replacing(/<[^>]*>/, with: "").replacing("&#8203;", with: "").trimmingCharacters(in: .whitespaces)
        return title.isEmpty ? words.more : title
    }
}

enum MarkdownTable {
    /// The header row, if there really is a separator row below it.
    static func header(_ line: String, _ below: String) -> [String]? {
        let t = below.trimmingCharacters(in: .whitespaces)
        guard t.hasPrefix("|"), t.contains("-"), t.allSatisfy({ "|-: ".contains($0) }) else { return nil }
        return fields(line)
    }

    static func fields(_ line: String) -> [String] {
        var fields = [""], escaped = false
        for c in line.trimmingCharacters(in: .whitespaces) {
            if escaped { fields[fields.count - 1] += c == "|" ? "|" : "\\\(c)"; escaped = false }
            else if c == "\\" { escaped = true }
            else if c == "|" { fields.append("") }
            else { fields[fields.count - 1].append(c) }
        }
        if escaped { fields[fields.count - 1] += "\\" }
        fields.removeFirst()
        if fields.last?.allSatisfy(\.isWhitespace) == true { fields.removeLast() }
        return fields.map { $0.trimmingCharacters(in: .whitespaces) }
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
