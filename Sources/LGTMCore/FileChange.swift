import Foundation

/// What a pull request changes in one file, read from the diff.
public struct FileChange: Identifiable, Hashable, Sendable {
    public enum Kind: Sendable { case modified, added, deleted, renamed }
    public struct Line: Identifiable, Hashable, Sendable {
        /// `hunk`: the start of a section, its text names the place.
        public enum Kind: Sendable { case added, removed, same, hunk }
        public let id: Int
        public let kind: Kind
        public let old: Int?
        public let new: Int?
        public let text: String
        /// The characters that differ from the line opposite.
        public internal(set) var differs: Range<Int>?
    }

    public internal(set) var path: String
    public internal(set) var previously: String?
    public internal(set) var kind = Kind.modified
    public internal(set) var binary = false
    public internal(set) var lines: [Line] = []
    public internal(set) var plus = 0
    public internal(set) var minus = 0

    public var id: String { path }
    public var name: String { path.split(separator: "/").last.map(String.init) ?? path }
    public var folder: String { path.split(separator: "/").dropLast().joined(separator: "/") }
    /// Lock files are full of checksums that nobody reads.
    public var generated: Bool {
        name.hasSuffix(".lock") || name.hasSuffix(".lock.hcl") || ["package-lock.json", "pnpm-lock.yaml", "go.sum"].contains(name)
    }

    public static func parse(_ diff: Data) -> [FileChange] {
        var all: [FileChange] = [], current: FileChange?, number = 0
        var old = 0, new = 0, oldLeft = 0, newLeft = 0
        func finish() {
            guard var a = current else { return }
            a.highlight()
            all.append(a)
        }
        // Split by bytes: To Swift, "\r\n" is a single character.
        for piece in diff.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false) {
            let line = String(decoding: piece.last == UInt8(ascii: "\r") ? piece.dropLast() : piece, as: UTF8.self)
            // Inside a hunk only the announced lines count. Otherwise deleted text could look like a file header.
            if oldLeft > 0 || newLeft > 0, current != nil {
                let text = String(line.dropFirst())
                number += 1
                switch line.first {
                case "+":
                    current!.lines.append(.init(id: number, kind: .added, old: nil, new: new, text: text)); current!.plus += 1
                    new += 1; newLeft -= 1
                case "-":
                    current!.lines.append(.init(id: number, kind: .removed, old: old, new: nil, text: text)); current!.minus += 1
                    old += 1; oldLeft -= 1
                case "\\": break
                default:
                    current!.lines.append(.init(id: number, kind: .same, old: old, new: new, text: text))
                    old += 1; new += 1; oldLeft -= 1; newLeft -= 1
                }
            } else if line.hasPrefix(ForeignText.Git.file) {
                finish()
                current = FileChange(path: name(fromHeader: String(line.dropFirst(ForeignText.Git.file.count))))
            } else if current == nil { continue }
            else if line.hasPrefix("@@"), let m = line.prefixMatch(of: /@@ -(\d{1,9})(?:,(\d{1,9}))? \+(\d{1,9})(?:,(\d{1,9}))? @@ ?/) {
                old = Int(m.1)!; oldLeft = m.2.map { Int($0)! } ?? 1
                new = Int(m.3)!; newLeft = m.4.map { Int($0)! } ?? 1
                number += 1
                current!.lines.append(.init(id: number, kind: .hunk, old: nil, new: nil, text: String(line[m.range.upperBound...])))
            } else if line.hasPrefix(ForeignText.Git.added) { current!.kind = .added }
            else if line.hasPrefix(ForeignText.Git.deleted) { current!.kind = .deleted }
            else if line.hasPrefix(ForeignText.Git.from) { current!.previously = unquoted(String(line.dropFirst(ForeignText.Git.from.count))); current!.kind = .renamed }
            else if line.hasPrefix(ForeignText.Git.to) { current!.path = unquoted(String(line.dropFirst(ForeignText.Git.to.count))) }
            else if ForeignText.Git.binary.contains(where: line.hasPrefix) { current!.binary = true }
            else if line.hasPrefix("--- ") || line.hasPrefix("+++ "), case let n = unquoted(String(line.dropFirst(4))), n != "/dev/null" {
                current!.path = String(n.dropFirst(2))
            }
        }
        finish()
        return all
    }

    /// "a/x b/x" -> "x". For renamed files the name follows once more, without ambiguity.
    private static func name(fromHeader k: String) -> String {
        if k.hasPrefix("\""), let r = k.range(of: "\" ") { return String(unquoted(String(k[..<r.lowerBound]) + "\"").dropFirst(2)) }
        let half = k.dropLast((k.count + 1) / 2)
        if k.count % 2 == 1, k.hasPrefix("a/"), k.hasSuffix(" b/" + half.dropFirst(2)) { return String(half.dropFirst(2)) }
        return k.components(separatedBy: " b/").last ?? k
    }

    /// Git puts names with special characters in quotes and writes the bytes in octal.
    private static func unquoted(_ s: String) -> String {
        guard s.hasPrefix("\""), s.count >= 2, s.hasSuffix("\"") else { return s.hasSuffix("\t") ? String(s.dropLast()) : s }
        var bytes: [UInt8] = [], rest = s.utf8.dropFirst().dropLast()
        while let b = rest.popFirst() {
            guard b == UInt8(ascii: "\\"), let n = rest.popFirst() else { bytes.append(b); continue }
            if n >= UInt8(ascii: "0"), n <= UInt8(ascii: "7") {
                let octal = String(decoding: [n] + rest.prefix(2), as: UTF8.self)
                rest = rest.dropFirst(2)
                bytes.append(UInt8(octal, radix: 8) ?? UInt8(ascii: "?"))
            } else { bytes.append(["t": 9, "n": 10, "r": 13][Character(UnicodeScalar(n))] ?? n) }
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// When as many new lines follow as old ones, they belong together in pairs.
    private mutating func highlight() {
        var i = 0
        while i < lines.count {
            guard lines[i].kind == .removed else { i += 1; continue }
            let a = i
            while i < lines.count, lines[i].kind == .removed { i += 1 }
            let b = i
            while i < lines.count, lines[i].kind == .added { i += 1 }
            guard b - a == i - b, b - a <= 100 else { continue }
            for k in 0..<(b - a) {
                (lines[a + k].differs, lines[b + k].differs) = Self.difference(lines[a + k].text, lines[b + k].text)
            }
        }
    }

    private static func difference(_ x: String, _ y: String) -> (Range<Int>?, Range<Int>?) {
        guard x.utf8.count < 1000, y.utf8.count < 1000 else { return (nil, nil) }
        let a = Array(x), b = Array(y), shorter = min(a.count, b.count)
        var front = 0, back = 0
        while front < shorter, a[front] == b[front] { front += 1 }
        while back < shorter - front, a[a.count - 1 - back] == b[b.count - 1 - back] { back += 1 }
        let common = a[..<front].count { !$0.isWhitespace } + a[(a.count - back)...].count { !$0.isWhitespace }
        // If the lines have hardly anything in common, everything would be marked, and so nothing would be.
        guard common * 3 >= shorter, common > 0 else { return (nil, nil) }
        // Up to the word boundary: "28.5.0" instead of just "5".
        func isWord(_ c: Character) -> Bool { c.isLetter || c.isNumber || ".-_".contains(c) }
        let differs = front < a.count - back || front < b.count - back
        if differs {
            let atStart = [a, b].contains { front < $0.count - back && isWord($0[front]) }
            let atEnd = [a, b].contains { front < $0.count - back && isWord($0[$0.count - back - 1]) }
            if atStart { while front > 0, isWord(a[front - 1]) { front -= 1 } }
            if atEnd { while back > 0, isWord(a[a.count - back]) { back -= 1 } }
        }
        func range(_ line: [Character]) -> Range<Int>? { front < line.count - back ? front..<(line.count - back) : nil }
        return (range(a), range(b))
    }
}
