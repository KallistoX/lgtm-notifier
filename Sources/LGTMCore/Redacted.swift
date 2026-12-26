/// For everything that should never end up in a log by accident: Only a placeholder is printed.
public protocol Redacted: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {}
public extension Redacted {
    var description: String { "***" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: []) }
}
