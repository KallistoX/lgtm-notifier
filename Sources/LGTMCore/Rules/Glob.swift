import Foundation

/// Patterns the way Gitea compares them (`modules/glob/glob.go`, 28.5.0): `*` and `?` stop at the separators, `**` does not.
///
/// Written out instead of handing it to regular expressions, because those differ between Swift, Rust and Go. Every step works on single code points,
/// like Gitea: for it the two ways to write "é" are different.
struct Glob {
    private typealias Scalar = Unicode.Scalar
    private enum Characters {
        case anyButNewline, noneOf([Scalar]), oneOf([ClosedRange<Scalar>], except: Bool)
        func contains(_ c: Scalar) -> Bool {
            switch self {
            case .anyButNewline: c != "\n"
            case .noneOf(let s): !s.contains(c)
            case .oneOf(let ranges, let except): ranges.contains { $0.contains(c) } != except
            }
        }
    }
    private indirect enum Part { case one(Characters), many(Characters), either([[Part]]) }
    private let parts: [Part]

    static func isPattern(_ s: String) -> Bool { s.unicodeScalars.contains { #"*?\[]{}"#.unicodeScalars.contains($0) } }
    static func matches(_ text: String, _ pattern: String, separators: String = "") -> Bool { Glob(pattern, separators: separators)?.matches(text) ?? false }

    /// `nil` if the pattern is empty or incomplete. The same for some that Gitea would accept but nobody writes: `[]a]` and `[[:alpha:]]`.
    init?(_ pattern: String, separators: String = "") {
        var rest = ArraySlice(pattern.unicodeScalars)
        guard !rest.isEmpty, let all = Self.read(&rest, inBraces: false, separators.isEmpty ? .anyButNewline : .noneOf(Array(separators.unicodeScalars))) else { return nil }
        parts = [.either(all)]
    }

    /// The alternatives up to the closing brace, outside of braces only one.
    private static func read(_ rest: inout ArraySlice<Scalar>, inBraces: Bool, _ one: Characters) -> [[Part]]? {
        var all: [[Part]] = [], current: [Part] = []
        while let c = rest.popFirst() {
            switch c {
            case "}" where inBraces: return all + [current]
            case "," where inBraces: all.append(current); current = []
            case "*" where rest.first == "*": rest.removeFirst(); current.append(.many(.anyButNewline))
            case "*": current.append(.many(one))
            case "?": current.append(.one(one))
            case "[":
                guard let set = readSet(&rest) else { return nil }
                current.append(.one(set))
            case "{":
                guard let inner = read(&rest, inBraces: true, one) else { return nil }
                current.append(.either(inner))
            case "\\":
                guard let next = rest.popFirst() else { return nil }
                current.append(.one(.oneOf([next...next], except: false)))
            default: current.append(.one(.oneOf([c...c], except: false)))
            }
        }
        return inBraces ? nil : [current]
    }

    /// `[a-z_]` or `[!a-z_]`, after the opening bracket.
    private static func readSet(_ rest: inout ArraySlice<Scalar>) -> Characters? {
        let except = rest.first == "!"
        if except { rest.removeFirst() }
        var found: [(Scalar, escaped: Bool)] = []
        while let c = rest.popFirst() {
            if c == "]" { return ranges(found).map { .oneOf($0, except: except) } }
            if c != "\\" { found.append((c, false)) } else if let next = rest.popFirst() { found.append((next, true)) }
        }
        return nil
    }
    private static func ranges(_ found: [(Scalar, escaped: Bool)]) -> [ClosedRange<Scalar>]? {
        func sign(_ i: Int, _ c: Scalar) -> Bool { i < found.count && found[i].0 == c && !found[i].escaped }
        var result: [ClosedRange<Scalar>] = [], i = 0
        while i < found.count {
            // The beginning of a named set.
            if sign(i, "["), sign(i + 1, ":") { return nil }
            let first = found[i].0, isRange = sign(i + 1, "-") && i + 2 < found.count, last = isRange ? found[i + 2].0 : first
            guard first <= last else { return nil }
            result.append(first...last)
            i += isRange ? 3 : 1
        }
        return result.isEmpty ? nil : result
    }

    func matches(_ text: String) -> Bool {
        let text = Array(text.unicodeScalars)
        return Self.ends(parts, text, from: [0]).contains(text.count)
    }
    /// Every place in the text where the parts can end. That way a pattern with many `*` does not take forever.
    private static func ends(_ parts: [Part], _ text: [Scalar], from starts: Set<Int>) -> Set<Int> {
        parts.reduce(starts) { places, part in
            switch part {
            case .one(let c): return Set(places.filter { $0 < text.count && c.contains(text[$0]) }.map { $0 + 1 })
            case .many(let c):
                var result = places
                for start in places {
                    var i = start
                    while i < text.count, c.contains(text[i]), result.insert(i + 1).inserted { i += 1 }
                }
                return result
            case .either(let all): return all.reduce(into: []) { $0.formUnion(ends($1, text, from: places)) }
            }
        }
    }
}
