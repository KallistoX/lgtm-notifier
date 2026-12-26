import Foundation

/// A date from the text of a check: "waiting until 2026-12-28 02:08 UTC". Gitea has no date for checks (28.4.0), so any text with a date in ISO format
/// counts, no matter from which service. Without a time zone it is UTC.
public struct DueDate: Hashable, Sendable {
    public let end: Date
    let hasTime: Bool
    let place: Range<String.Index>

    static func parse(_ text: String) -> DueDate? {
        guard let r = text.range(of: ForeignText.date, options: .regularExpression) else { return nil }
        let t = text[r], numbers = t.prefix(16).split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
        let hasTime = numbers.count == 5
        guard hasTime || numbers.count == 3 else { return nil }
        var components = DateComponents(year: numbers[0], month: numbers[1], day: numbers[2])
        if hasTime { components.hour = numbers[3]; components.minute = numbers[4] }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        // Otherwise the calendar turns February 30 into March 2.
        guard components.isValidDate(in: calendar), let d = calendar.date(from: components) else { return nil }
        return DueDate(end: d.addingTimeInterval(-offset(t.dropFirst(16))), hasTime: hasTime, place: r)
    }

    /// "+01:00" -> 3600
    private static func offset(_ rest: Substring) -> TimeInterval {
        guard let i = rest.firstIndex(where: { $0 == "+" || $0 == "-" }) else { return 0 }
        let z = rest[i...].filter(\.isNumber)
        guard z.count == 4, let h = Double(z.prefix(2)), let m = Double(z.suffix(2)) else { return 0 }
        return (h * 3600 + m * 60) * (rest[i] == "-" ? -1 : 1)
    }

    /// In local time and written the way `locale` does it. A day without a time stays the same day.
    public func text(_ zone: TimeZone = .current, _ locale: Locale = .current) -> String {
        let style = Date.FormatStyle(locale: locale, timeZone: hasTime ? zone : .gmt).weekday(.abbreviated).day().month(.abbreviated)
        return end.formatted(hasTime ? style.hour().minute() : style)
    }
}

public extension Check {
    /// What the check is waiting for. `nil`: not for a date, or it has already passed.
    func waitsUntil(_ now: Date = .now) -> DueDate? {
        guard status == ForeignText.Status.pending, let f = DueDate.parse(description ?? ""), f.end > now else { return nil }
        return f
    }
    /// Renovate holds updates back until they are old enough and does not give a date. The name of its check can be changed there (`statusCheckNames`),
    /// so the text counts.
    internal var waitsForMinimumAge: Bool {
        status == ForeignText.Status.pending && (description ?? "").range(of: ForeignText.Renovate.minimumAge, options: .caseInsensitive) != nil
    }
    /// Open, but nothing happens until another day.
    internal func isDormant(_ now: Date) -> Bool { waitsUntil(now) != nil || waitsForMinimumAge }
    /// The description for display, with the date in local time for open checks.
    var display: String? { display(.current, .current) }
    internal func display(_ zone: TimeZone, _ locale: Locale) -> String? {
        guard let d = description, !d.isEmpty else { return nil }
        guard state == .open, let f = DueDate.parse(d) else { return d }
        return d.replacingCharacters(in: f.place, with: f.text(zone, locale))
    }
}

extension Check {
    /// The same check with a later due date, for the sample data.
    func shifted(days: Int) -> Check {
        guard days > 0, status == ForeignText.Status.pending, let d = description, let f = DueDate.parse(d) else { return self }
        let newest = f.end.addingTimeInterval(Double(days) * 86400).formatted(.iso8601)
        return Check(id: id, context: context, status: status, description: d.replacingCharacters(in: f.place, with: newest), targetUrl: targetUrl)
    }
}

public extension Pull {
    /// Nothing is open any more except checks that wait for another day.
    internal func isDormant(_ now: Date) -> Bool { !openChecks.isEmpty && !requiredPending && openChecks.allSatisfy { $0.isDormant(now) } }
    /// The pull request only waits for a date, with several of them for the last one. Also `nil` if one of them is unknown.
    func waitsUntil(_ now: Date = .now) -> DueDate? {
        let dueDates = openChecks.map { $0.waitsUntil(now) }
        guard !requiredPending, !dueDates.contains(nil) else { return nil }
        return dueDates.compactMap(\.self).max { $0.end < $1.end }
    }
}

public extension PullGroup {
    /// The newest first, scheduled ones by their date, those without a date last.
    func sorted(_ all: [Pull], _ now: Date = .now) -> [Pull] {
        let newest = all.sorted { ($0.pr.updatedAt, $0.id) > ($1.pr.updatedAt, $1.id) }
        guard self == .scheduled else { return newest }
        return newest.map { ($0, $0.waitsUntil(now)?.end ?? .distantFuture) }.sorted { ($0.1, $0.0.id) < ($1.1, $1.0.id) }.map(\.0)
    }
}
