import Foundation

/// The place in the log where a job failed. Logs are text from outside: Here it is only shortened and cleaned.
public struct LogExcerpt: Hashable, Sendable {
    public enum Kind: Sendable {
        case error
        /// There are several, and it is not certain which one made the job fail.
        case lastError
        /// No error message found, only the end of the log.
        case end
    }
    public struct Line: Hashable, Sendable {
        public let text: String
        /// The error message itself.
        public let isRed: Bool
    }

    public let kind: Kind
    /// The last line is the error message or the end of the log.
    public let lines: [Line]
    /// There is more before this, but only in Gitea.
    public let isTruncated: Bool

    /// The error message with the two lines before it, not counting blank ones.
    public var short: [Line] { lines.filter { !$0.text.allSatisfy(\.isWhitespace) }.suffix(3) }

    static let maxLines = 2000
    private static let marker = Array(ForeignText.Runner.error.utf8)

    /// `cutOff`: Only the end of the log was loaded, so the first line is probably incomplete.
    init(_ log: Data, cutOff: Bool, job: Job) {
        var raw = Array(log).split(separator: 0x0A, omittingEmptySubsequences: false).map(RawLine.init)
        if cutOff, raw.count > 1 { raw.removeFirst() }
        while raw.last?.isBlank == true { raw.removeLast() }

        let errors = raw.indices.filter { raw[$0].text.starts(with: Self.marker) }
        let position: Int?
        if errors.count == 1, !cutOff {
            (kind, position) = (.error, errors[0])
        } else if let last = errors.last {
            // Gitea does not say which step wrote which line. The time is only a hint.
            let time = job.redStep?.period
            let matching = errors.filter { i in time.map { z in raw[i].time.map(z.contains) ?? false } ?? false }
            (kind, position) = matching.count == 1 ? (.error, matching[0]) : (.lastError, last)
        } else {
            (kind, position) = (.end, nil)
        }

        let until = position.map { $0 + 1 } ?? raw.count, from = max(0, until - Self.maxLines)
        lines = (from..<until).compactMap { i in
            if i == position { return Line(text: cleaned(raw[i].text.dropFirst(Self.marker.count)), isRed: true) }
            return withoutMarker(cleaned(raw[i].text)).map { Line(text: $0, isRed: false) }
        }
        isTruncated = cutOff || from > 0
    }
}

private extension Job.Step {
    /// With some slack, because Gitea only gives whole seconds, and the runner has a different clock.
    var period: ClosedRange<Date>? {
        guard let a = startedAt, let b = completedAt, a.timeIntervalSince1970 > 0, b >= a else { return nil }
        return (a - 2)...(b + 2)
    }
}

/// Gitea puts a time stamp in front of every line: "2026-12-23T09:00:11.1234567Z Text".
private struct RawLine {
    let text: ArraySlice<UInt8>
    private let stamp: ArraySlice<UInt8>
    var isBlank: Bool { text.allSatisfy { $0 == 0x20 || $0 == 0x0D } }
    var time: Date? { try? Date(String(decoding: stamp.prefix(19), as: UTF8.self) + "Z", strategy: .iso8601) }

    init(_ z: ArraySlice<UInt8>) {
        let s = z.prefix(36).prefix { $0 != 0x20 }, a = s.startIndex
        if s.count > 19, s.last == UInt8(ascii: "Z"), s[a + 4] == UInt8(ascii: "-"), s[a + 10] == UInt8(ascii: "T"), s.prefix(4).allSatisfy({ 0x30...0x39 ~= $0 }) {
            stamp = s; text = z[s.endIndex...].dropFirst()
        } else { stamp = []; text = z }
    }
}

/// Markers of the runner that only Gitea's own page uses. The text after them stays. `nil`: a line without content.
private func withoutMarker(_ t: String) -> String? {
    if ForeignText.Runner.end.contains(t) { return nil }
    for m in ForeignText.Runner.start where t.hasPrefix(m) { return String(t.dropFirst(m.count)) }
    return t
}

/// Without color codes, control characters and anything invisible that makes text look different from what it is.
private func cleaned(_ raw: ArraySlice<UInt8>) -> String {
    enum State { case text, esc, csi, command, commandEsc }
    // Progress output overwrites itself. What is there in the end counts.
    let visible = raw.split(separator: 0x0D).last ?? []
    var result = String.UnicodeScalarView(), length = 0, state = State.text
    for s in String(decoding: visible, as: UTF8.self).unicodeScalars {
        switch state {
        case .esc: state = switch s { case "[": .csi; case "]", "P", "X", "^", "_": .command; case " "..."/": .esc; default: .text }
        case .csi: if "@"..."~" ~= s { state = .text }
        case .command: if s == "\u{7}" { state = .text } else if s == "\u{1B}" { state = .commandEsc }
        case .commandEsc: state = s == "\\" ? .text : .command
        case .text:
            if s == "\u{1B}" { state = .esc; continue }
            guard length < 500 else { result.append("…"); return String(result) }
            if s == "\t" { result.append(contentsOf: "    ".unicodeScalars); length += 4; continue }
            if !(" "..."~" ~= s) {
                switch s.properties.generalCategory {
                case .control, .lineSeparator, .paragraphSeparator: continue
                // The joiner holds composed emoji together.
                case .format where s != "\u{200D}": continue
                default: break
                }
            }
            result.append(s); length += 1
        }
    }
    return String(result)
}
