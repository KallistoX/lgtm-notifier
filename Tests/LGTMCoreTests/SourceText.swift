import Foundation

/// A string from Swift source text. Whatever is inserted appears as "%@", as in the catalog.
struct StringLiteral: Hashable {
    let text: String
    let line: Int
}

/// Reads just enough Swift to find every string, also in interpolations. Comments do not count.
struct SourceText {
    struct NotUnderstood: Error { let line: Int }
    private(set) var strings: [StringLiteral] = []
    /// The rest without comments and strings.
    private(set) var code = ""
    private let z: [Character]
    private var i = 0
    private var line = 1

    init(_ text: String) throws {
        // "\r\n" would be a single character for Swift.
        z = Array(text.replacingOccurrences(of: "\r\n", with: "\n"))
        while i < z.count { try step() }
    }

    private func isShown(_ s: String, _ ab: Int = 0) -> Bool {
        let a = Array(s)
        return i + ab + a.count <= z.count && a.indices.allSatisfy { z[i + ab + $0] == a[$0] }
    }
    @discardableResult private mutating func advance(_ n: Int = 1) -> Character {
        let c = z[i]
        for _ in 0..<n { if z[i] == "\n" { line += 1 }; i += 1 }
        return c
    }

    private mutating func step() throws {
        if isShown("//") { while i < z.count, z[i] != "\n" { advance() } }
        else if isShown("/*") {
            var depth = 0
            repeat {
                if isShown("/*") { depth += 1; advance(2) } else if isShown("*/") { depth -= 1; advance(2) }
                else if i < z.count { advance() } else { throw NotUnderstood(line: line) }
            } while depth > 0
        } else {
            var grid = 0
            while i + grid < z.count, z[i + grid] == "#" { grid += 1 }
            if i + grid < z.count, z[i + grid] == "\"" { try chain(grid) } else { code.append(advance()) }
        }
    }

    private mutating func chain(_ grid: Int) throws {
        let start = line, room = strings.count, fence = String(repeating: "#", count: grid)
        advance(grid)
        let long = isShown("\"\"\"")
        advance(long ? 3 : 1)
        let end = (long ? "\"\"\"" : "\"") + fence, escape = "\\" + fence
        var text = ""
        while !isShown(end) {
            guard i < z.count, long || z[i] != "\n" else { throw NotUnderstood(line: start) }
            if isShown(escape + "(") {
                advance(grid + 2)
                text += "%@"
                var depth = 1
                while depth > 0 {
                    guard i < z.count else { throw NotUnderstood(line: start) }
                    if z[i] == "(" { depth += 1 } else if z[i] == ")" { depth -= 1 }
                    if depth == 0 { advance() } else { try step() }
                }
            } else if isShown(escape), i + grid + 1 < z.count {
                advance(grid + 1)
                let c = advance()
                switch c {
                case "n": text += "\n"
                case "t": text += "\t"
                case "u":
                    var hex = ""
                    while i < z.count, z[i] != "}" { hex.append(advance()) }
                    if i < z.count { advance() }
                    text += UInt32(hex.dropFirst(), radix: 16).flatMap(UnicodeScalar.init).map { String($0) } ?? ""
                default: text.append(c)
                }
            } else { text.append(advance()) }
        }
        advance(end.count)
        strings.insert(StringLiteral(text: text, line: start), at: room)
    }
}

/// What texts in the package can get wrong. Only computes, so that the check can be checked, too.
enum TextCheck {
    /// Texts in the package that look like display: several words, an umlaut or a capital letter at the start.
    static func core(_ q: SourceText, exceptions: Set<String>) -> [StringLiteral] {
        q.strings.filter { k in
            let t = k.text.replacingOccurrences(of: "%@", with: " ")
            return !exceptions.contains(k.text)
                && (t.contains(/\p{L}{2,}[,:.]? +\p{L}{2,}/) || t.contains(/[äöüßÄÖÜ„“]/) || t.contains(/^[^\p{L}]*\p{Lu}\p{Ll}/))
        }
    }

    /// Errors that do not go through `CoreError`.
    static func ownErrors(_ q: SourceText) -> [String] {
        q.code.matches(of: /\b(?:enum|struct|class|actor|extension)\s+(\w+)\s*:([^{]*)\{/)
            .filter { $0.2.contains(/\b(?:Localized)?Error\b/) }.map { String($0.1) }
    }

    /// Comparisons that depend on the language of the iPhone.
    static func dependsOnLanguage(_ q: SourceText) -> [String] {
        q.code.matches(of: /localized(?:Case|Standard|Compare)\w*|(?:lowercased|uppercased|capitalized)\(with/).map { String($0.0) }
    }
}
