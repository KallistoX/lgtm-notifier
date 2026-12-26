import Foundation

/// Until the end of 2026 the app stored what someone had chosen under German names. A device that has not saved since then still has those.
enum OlderNames {
    static func level(_ name: String) -> RepoLevel? { ["alle": .all, "meine": .mine, "aus": .hidden][name] }

    /// `NotificationChoice` with today's names. Anything else comes back unchanged.
    static func choice(_ data: Data) -> Data {
        guard var o = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let old = o.removeValue(forKey: "einzeln") as? [String: Any]
        else { return data }
        let reasons = ["bereit": "ready", "rot": "red", "neu": "new", "kommentar": "comment"]
        o["choices"] = Dictionary(old.map { (reasons[$0] ?? $0, reason($1)) }) { a, _ in a }
        o["evenIfHidden"] = o.removeValue(forKey: "trotzdem")
        return (try? JSONSerialization.data(withJSONObject: o)) ?? data
    }
    private static func reason(_ old: Any) -> Any {
        var o = renamed(old, ["an": "isOn", "verzoegerung": "delay"])
        if let l = o?["labels"], var labels = renamed(l, ["art": "kind", "ohneLabel": "unlabeled"]) {
            let kinds = ["alle": "all", "nur": "only", "ausser": "except"]
            if let k = labels["kind"] as? String { labels["kind"] = kinds[k] ?? k }
            o?["labels"] = labels
        }
        return o ?? old
    }
    private static func renamed(_ old: Any, _ names: [String: String]) -> [String: Any]? {
        (old as? [String: Any]).map { Dictionary($0.map { (names[$0] ?? $0, $1) }) { a, _ in a } }
    }
}
