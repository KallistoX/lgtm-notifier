import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import LGTMCore

/// Why the notifier does not work right now. The README lists the same messages. None of them contains anything secret, and no repository or title either.
package enum Problem: Error, Equatable, Sendable {
    case badSetting(String, String)
    case missingFile(String), emptyFile(String), unreadableFile(String)
    case badSetupCode, badToken
    case badCertificates(String), stateFolder
    case access(AccessError)
    case giteaUnreachable(String), giteaCertificate
    case relayUnreachable, relayBlocked
    /// The app has not stored any settings yet.
    case settingsMissing
    case settingsUnreadable, settingsTooNew

    /// It does not go away on its own.
    package var needsSomeone: Bool {
        switch self {
        case .giteaUnreachable, .relayUnreachable, .settingsMissing: false
        case .access(.notGitea): false
        default: true
        }
    }

    /// The word for it in the app.
    package var trouble: SenderTrouble? {
        switch self {
        case .access(.rejected), .access(.missingToken), .missingFile(SecretFiles.token), .emptyFile(SecretFiles.token), .unreadableFile(SecretFiles.token), .badToken:
            .tokenInvalid
        case .access(.tooManyScopes): .tooManyScopes
        case .access(.missingScopes): .missingScopes
        case .access(.publicOnly): .publicOnly
        case .access(.tooOld): .giteaTooOld
        case .access(.notGitea), .access(.invalidAddress), .giteaUnreachable, .giteaCertificate: .giteaUnreachable
        case .settingsUnreadable, .settingsTooNew: .settingsUnreadable
        case .badSetting, .missingFile, .emptyFile, .unreadableFile, .badSetupCode, .badCertificates, .stateFolder, .relayUnreachable, .relayBlocked, .settingsMissing: nil
        }
    }

    /// The token itself is the reason. That deserves a notification, because nothing else will arrive until someone does something.
    package var isAboutToken: Bool {
        switch trouble { case .tokenInvalid, .tooManyScopes, .missingScopes, .publicOnly: true; default: false }
    }

    package init(gitea error: any Error) {
        switch error {
        case let e as AccessError: self = .access(e)
        case let e as URLError where Self.certificate.contains(e.code): self = .giteaCertificate
        // Not its description: that one contains the address.
        case let e as URLError: self = .giteaUnreachable("network error \(e.errorCode)")
        case FetchError.http(let code): self = .giteaUnreachable("HTTP \(code)")
        case FetchError.incomplete: self = .giteaUnreachable("the list changed while reading it")
        case FetchError.tooLarge: self = .giteaUnreachable("the answer is too large")
        default: self = .giteaUnreachable("unexpected answer")
        }
    }
    private static let certificate: Set<URLError.Code> = [
        .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid,
    ]

    package var text: String {
        switch self {
        case .badSetting(let name, let expected): "\(name) has a value that does not work. It has to be \(expected). Change it and start the notifier again."
        case .missingFile(let f): "secrets/\(f) is missing. Create the file and paste \(Self.content(f)) into it."
        case .emptyFile(let f): "secrets/\(f) is empty. Paste \(Self.content(f)) into it."
        case .unreadableFile(let f): "The notifier may not read secrets/\(f). Run this next to compose.yaml: chmod 755 secrets && chmod 644 secrets/\(f)"
        case .badSetupCode: "secrets/setup-code does not hold a complete setup code. Copy it again from LGTM on your iPhone. It starts with lgtm-notifier://"
        case .badToken: "secrets/gitea-token does not hold a token. It has to be a single line with nothing else in it."
        case .badCertificates(let why): "CA_FILE does not work: \(why)."
        case .stateFolder: "The notifier cannot write to its state folder. Without it, it would forget what it has already sent. Check the volume for /state."
        case .access(.rejected): "Gitea does not accept the token. It was deleted or has expired. Create a new one and put it into secrets/gitea-token."
        case .access(.tooManyScopes): "The token may do more than it should. Create one with exactly read:repository and read:issue and put it into secrets/gitea-token."
        case .access(.missingScopes): "The token may do too little. Create one with exactly read:repository and read:issue and put it into secrets/gitea-token."
        case .access(.publicOnly): "The token only sees public repositories. Create one for all repositories and put it into secrets/gitea-token."
        case .access(.tooOld(let v)): "Gitea \(v.filter { $0.isLetter || $0.isNumber || ".+-".contains($0) }.prefix(40)) is too old. The notifier needs 1.27 or newer."
        case .access(.notGitea): "There is no Gitea at the address, or something in front of it answers instead."
        case .access(.invalidAddress): "The address of Gitea in the setup code does not work. Create a new setup code in LGTM."
        case .access(.missingToken): Self.badToken.text
        case .giteaUnreachable(let why): "Cannot read from Gitea (\(why)). Trying again."
        case .giteaCertificate: "Cannot connect to Gitea securely, probably because of its certificate. If you have your own certificate authority, set CA_FILE."
        case .relayUnreachable: "Cannot reach the relay. Without it nothing can be sent. Trying again."
        case .relayBlocked: "The relay has blocked this device. Asking again once a day."
        case .settingsMissing: "LGTM has not stored any settings yet. Open the app on your iPhone."
        case .settingsUnreadable: "Cannot read the settings from LGTM. Open the app on your iPhone. If that does not help, create a new setup code there."
        case .settingsTooNew: "LGTM is newer than this notifier. Update the notifier."
        }
    }
    private static func content(_ file: String) -> String { file == SecretFiles.token ? "your token from Gitea" : "the setup code from LGTM" }
}
