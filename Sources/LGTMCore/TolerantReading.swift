import Foundation

// App and sender are updated separately. What one side does not know yet is skipped, so that the rest still counts.

private struct Readable<T: Decodable>: Decodable {
    let value: T?
    init(from d: any Decoder) throws { value = try? T(from: d) }
}

extension KeyedDecodingContainer {
    /// `nil`: missing or unknown.
    func readable<T: Decodable>(_ k: Key) -> T? { (try? decodeIfPresent(Readable<T>.self, forKey: k))??.value }
    /// Only the entries this version understands.
    func readable<T: Decodable>(_ k: Key) -> [String: T] { ((readable(k) as [String: Readable<T>]?) ?? [:]).compactMapValues(\.value) }
    func readable<T: Decodable>(_ k: Key) -> [T] { ((readable(k) as [Readable<T>]?) ?? []).compactMap(\.value) }
}

/// Is everything from `original` still there after reading it and writing it `again`? The order does not matter, additions neither.
func losesNothing(_ original: Data, _ again: Data) -> Bool {
    guard let a = try? JSONSerialization.jsonObject(with: original), let b = try? JSONSerialization.jsonObject(with: again) else { return false }
    return contained(a, in: b)
}

private func contained(_ a: Any, in b: Any?) -> Bool {
    switch a {
    case is NSNull: return true
    case let a as [String: Any]:
        guard let b = b as? [String: Any] else { return false }
        return a.allSatisfy { contained($1, in: b[$0]) }
    case let a as [Any]:
        guard let b = b as? [Any] else { return false }
        // Lists of names can be long.
        if let a = a as? [String], let b = b as? [String] { return Set(a).isSubset(of: b) }
        return a.allSatisfy { x in b.contains { contained(x, in: $0) } }
    case let a as String: return a == b as? String
    case let a as NSNumber: return a == b as? NSNumber
    default: return false
    }
}
