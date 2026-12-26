import Foundation

/// How the app recognizes text from elsewhere. None of this is ever translated, even if it looks like a sentence: It has to be exactly what the other
/// service writes. It is compared without any language rules.
enum ForeignText {
    /// Texts that Gitea always sends in English (28.4.0). To keep it that way, `HTTPClient` always asks for English.
    enum Gitea {
        /// The text of a check that is running. The state alone does not tell.
        static let running = "In progress"
        /// How Gitea refuses a merge when everything else that the rule demands is fine. No other wording counts.
        static let onlyProtected = "Changed protected files"
        /// How Gitea says that the token lacks a scope. After it come the scopes the token has, in Gitea's own order (28.0 to 28.5).
        static let scopeMissing = "token does not have at least one of required scope(s)", scopes = ", token scope="
    }

    /// The state of a check.
    enum Status {
        static let success = "success", failure = "failure", error = "error", skipped = "skipped", pending = "pending", warning = "warning"
    }

    /// What someone says in a review.
    enum Review { static let approved = "APPROVED", changesRequested = "REQUEST_CHANGES" }

    /// State and result of a run and its steps.
    enum Run {
        static let waiting: Set<String?> = ["queued", "pending", "requested", "waiting"]
        static let running = "in_progress", completed = "completed"
        static let success = "success", failure = "failure", canceled = "cancelled", skipped = "skipped"
    }

    /// Answers during sign-in, a fixed standard (OAuth 2).
    enum SignIn {
        static let denied = "access_denied"
        /// How Gitea 28.4.0 reports expired, revoked, and that the application was deleted.
        static let expired: Set<String> = ["unauthorized_client", "invalid_grant", "invalid_client"]
        /// The answer to an invented code: Gitea knows the application, or it does not.
        static let known = "unauthorized_client", unknown = "invalid_client"
        /// After that, what is wrong with the entry (28.0 to 29-dev). `onlyTheCode`: nothing, only the invented code is wrong.
        static let onlyTheCode = "client is not authorized", confidential = "invalid empty client secret", redirectMissing = "unexpected redirect URI"
        /// Gitea 28.0, if the entry was already allowed with other scopes.
        static let otherScopes = "a grant exists with different scope"
        /// The names of the built-in applications on Gitea's page.
        static let giteaApp = "Gitea App", gitCredentialOAuth = "git-credential-oauth"
    }

    /// Renovate: its check for the minimum release age and the table in its pull requests.
    enum Renovate {
        static let minimumAge = "not met minimum release age"
        static let package = "Package", change = "Change", kind = "Update", majorUpdate = "major"
    }

    /// In the text of a pull request, without "non-breaking" and "no breaking".
    static let breaking = #"(?<!non-)(?<!non )(?<!no )\bbreaking\b"#
    /// A date in ISO format, no matter from which service.
    static let date = #"(?<!\d)\d{4}-\d{2}-\d{2}(?!\d)([T ]\d{2}:\d{2}(:\d{2}(\.\d+)?)?( ?(UTC|GMT|Z)\b|[+-]\d{2}:?\d{2})?)?"#

    /// The header of a file in a diff.
    enum Git {
        static let file = "diff --git ", added = "new file", deleted = "deleted file", from = "rename from ", to = "rename to "
        static let binary = ["Binary files ", "GIT binary patch"]
    }

    /// Markers that the runner writes into the log.
    enum Runner {
        static let error = "##[error]"
        static let start = ["::group::", "##[group]", error], end: Set<String> = ["::endgroup::", "##[endgroup]"]
    }
}
