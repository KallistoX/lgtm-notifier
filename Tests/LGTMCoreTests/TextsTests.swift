import Foundation
import Testing
@testable import LGTMCore

/// Technical texts that nobody gets to see. Whatever someone reads belongs in the catalog of the app, not here.
private let coreExceptions: Set<String> = [
    // Headers
    "Authorization", "Bearer %@", "Content-Type", "Content-Range", "Accept-Encoding", "Accept-Language", "Range", "Retry-After", "If-None-Match",
    // What the app answers on its port (OAuthApp.swift)
    "HTTP/1.1 ", "404 Not Found", "302 Found", "Location", "Cache-Control", "Connection", "Content-Length",
    // Ends up in logs, so that no token does (SignIn.swift, OAuthApp.swift, Merger.swift)
    "Tokens", "Attempt", "PortAnswer", "MergeCredential", "ReadAccess",
    // The request for a break, and the format of a point in time in headers (ReadAccess.swift)
    "Retry-After", "EEE, dd MMM yyyy HH:mm:ss zzz",
    // Labels as Gitea suggests them (NotificationChoice.swift)
    "Kind/Bug", "Kind/Documentation", "Kind/Enhancement", "Kind/Feature", "Kind/Security", "Priority/High", "Priority/Low",
    // The columns of Renovate's table (GiteaAnswers.swift)
    "Package", "Change", "Update",
    // Scopes and a field name for Gitea
    "read:repository read:issue openid", "Do",
]

/// Errors the app never shows. The notifier writes its own messages, and `CaseFile` only talks to tests.
private let notifierErrors: Set<String> = ["AccessError", "Problem", "Unreadable"]

/// Reads the source text of the package.
@Suite struct TextsTests {
    private static let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    private func read(_ path: String) throws -> Data { try Data(contentsOf: Self.root.appending(path: path)) }

    private func files(_ folder: String, minimum: Int = 10) throws -> [(name: String, q: SourceText)] {
        let names = try FileManager.default.subpathsOfDirectory(atPath: Self.root.appending(path: folder).path).filter { $0.hasSuffix(".swift") }.sorted()
        try #require(names.count >= minimum)
        return try names.map { n in
            do { return ("\(folder)/\(n)", try SourceText(String(decoding: read("\(folder)/\(n)"), as: UTF8.self))) }
            catch let e as SourceText.NotUnderstood { throw Unreadable(place: "\(n):\(e.line)") }
        }
    }
    private struct Unreadable: Error { let place: String }

    /// The app needs a sentence for every error from the core, otherwise it says "Gitea cannot be reached". With `CoreError` the build notices.
    @Test func everyErrorIsACoreError() throws {
        for (name, q) in try files("Sources/LGTMCore") {
            #expect(TextCheck.ownErrors(q).filter { !notifierErrors.contains($0) } == [], "\(name): errors here are `CoreError`, see CoreError.swift")
        }
    }
    @Test func theCoreDoesNotSpeak() throws {
        for (name, q) in try files("Sources/LGTMCore") {
            #expect(TextCheck.dependsOnLanguage(q) == [], "\(name): recognizing must not depend on the language of the iPhone")
            // The only things in there are what the app recognizes foreign texts by.
            // `CaseFile` only talks to tests.
            guard !["/ForeignText.swift", "/CaseFile.swift"].contains(where: name.hasSuffix) else { continue }
            for k in TextCheck.core(q, exceptions: coreExceptions) {
                Issue.record("\(name):\(k.line) \"\(k.text)\" looks like text for display. Such texts belong in the app")
            }
        }
    }
}

/// The check itself: Is a fixed text really noticed?
@Suite struct TextCheckTests {
    private func strings(_ s: String) throws -> [String] { try SourceText(s).strings.map(\.text) }

    @Test func findsStrings() throws {
        #expect(try strings(#"Text("Hello")  // "not" \#n /* "also /* "not" */ "not" */ f("b")"#) == ["Hello", "b"])
        #expect(try strings(##"f("a \(x ? "yes" : "no (\(n))") b", #"raw "x" \n \#(y)"#)"##) == ["a %@ b", "yes", "no (%@)", #"raw "x" \n %@"#])
        #expect(try strings("f(\"\"\"\ntwo \"lines\"\n\"\"\")") == ["\ntwo \"lines\"\n"])
        #expect(try strings(#"f("a\n\"b\"\u{2192}")"#) == ["a\n\"b\"→"])
        #expect(try SourceText("\n\nf(\"c\")").strings.first?.line == 3)
        #expect(throws: SourceText.NotUnderstood.self) { try SourceText("f(\"open\n)") }
    }

    @Test func fixedTextsInTheCoreAreNoticed() throws {
        func found(_ s: String) throws -> [String] { TextCheck.core(try SourceText(s), exceptions: ["In progress"]).map(\.text) }
        #expect(try found(#"["success", "head_commit_id", "api/v1/repos/\(r)", "\(a)#\(b)", "In progress", "%2B"]"#) == [])
        #expect(try found(#"["Schon gemergt", "Entwurf", "läuft", "\(n) Checks sind rot", "ist rot"]"#) == ["Schon gemergt", "Entwurf", "läuft", "%@ Checks sind rot", "ist rot"])
        #expect(TextCheck.dependsOnLanguage(try SourceText("a.localizedCaseInsensitiveContains(b); c.lowercased()")) == ["localizedCaseInsensitiveContains"])
        #expect(TextCheck.dependsOnLanguage(try SourceText("// a.localizedCompare(b)")) == [])
    }

    @Test func ownErrorsAreNoticed() throws {
        func found(_ s: String) throws -> [String] { TextCheck.ownErrors(try SourceText(s)) }
        #expect(try found("enum A: Error {}\nstruct B: Equatable, LocalizedError {}\nextension C: Sendable, Error {}") == ["A", "B", "C"])
        #expect(try found("enum A: CoreError, Equatable {}\nfunc f(_ e: any Error) {}\npublic protocol CoreError: Error {}") == [])
    }
}
