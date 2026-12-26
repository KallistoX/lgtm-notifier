import Foundation
import LGTMCore

package enum Program {
    package static let version = "1.0.0"

    /// `lgtm-notifier health`: for the container. Reads only the state, so it needs no open port.
    package static func isHealthy(_ settings: Settings, at now: Date = .now) -> Bool {
        Keeper.read(settings.state)?.healthyUntil.map { $0 > now } ?? false
    }

    /// Never ends on its own. A container that ends would start over and over again, and the reason would be hard to find in the log.
    package static func run(_ environment: [String: String], log: Log = .output) async {
        do {
            let s = try Settings(environment)
            try Certificates().prepare(own: s.caFile, state: s.state)
            log("lgtm-notifier \(version) started. Looking every \(s.interval) seconds.")
            await Notifier(s, version: version, log: log).run()
        } catch {
            while !Task.isCancelled {
                log("PROBLEM: \(error.text)")
                try? await Task.sleep(for: .seconds(3600))
            }
        }
    }
}
