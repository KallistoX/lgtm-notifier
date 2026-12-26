import Foundation
import LGTMCore

/// What whoever runs the notifier can set. A value it does not understand stops it: otherwise a typo would only be noticed once a notification is missing.
package struct Settings: Equatable, Sendable {
    /// Seconds between two looks at Gitea.
    package var interval = 60
    /// Another way to Gitea, for example inside the same container network.
    package var internalURL: String?
    /// Another certificate authority, in addition to the usual ones.
    package var caFile: String?
    package var secrets = URL(filePath: "/secrets"), state = URL(filePath: "/state")

    package init() {}
    package init(_ environment: [String: String]) throws(Problem) {
        // Compose passes on an empty value if someone leaves it out there.
        func value(_ name: String) -> String? {
            let v = environment[name]?.trimmingCharacters(in: .whitespacesAndNewlines)
            return v?.isEmpty == false ? v : nil
        }
        if let v = value("CHECK_EVERY") {
            // The relay allows ten requests a minute, and the app expects to hear from the notifier every hour.
            guard let n = Int(v), (15...1800).contains(n) else { throw .badSetting("CHECK_EVERY", "a number of seconds from 15 to 1800") }
            interval = n
        }
        internalURL = value("GITEA_INTERNAL_URL")
        if let internalURL, !ReadAccess.accepts(internalURL: internalURL) { throw .badSetting("GITEA_INTERNAL_URL", "an address like http://gitea:3000") }
        caFile = value("CA_FILE")
        if let v = value("SECRETS_FOLDER") { secrets = URL(filePath: v) }
        if let v = value("STATE_FOLDER") { state = URL(filePath: v) }
    }
}
