import Foundation
import Testing
@testable import LGTMCore

private extension SignInForm {
    mutating func go() throws -> Int {
        let n = begin()
        return try #require(n)
    }
}

/// The start screen as a sequence of inputs and answers.
@Suite struct SignInFormTests {
    private struct Mishap: Error {}
    private func checked(_ present: Bool) throws -> SignInForm {
        var f = SignInForm(address: "git.test")
        f.found(present, try f.go())
        return f
    }
    private func withIDs(_ readingID: String = "abc", _ mergingID: String = "def") throws -> SignInForm {
        var f = try checked(false)
        f.choice = .own; f.readingID = readingID; f.mergingID = mergingID
        return f
    }

    @Test func onlyTheAddressAtFirst() throws {
        var f = SignInForm(address: " ")
        #expect(!f.checked && !f.ready && f.method == nil && !f.showsChoice)
        let isBlank = f.begin()
        #expect(isBlank == nil)
        f.address = "git.test"
        #expect(f.ready)
        _ = try f.go()
        #expect(f.running && !f.ready)
        // Tapping twice starts nothing twice.
        let second = f.begin()
        #expect(second == nil)
    }

    @Test func configured() throws {
        let f = try checked(true)
        #expect(f.checked && f.configured == true && !f.showsChoice && f.ready && f.method == .configured && !f.running)
    }

    @Test func automaticIsPreselected() throws {
        let f = try checked(false)
        #expect(f.checked && f.showsChoice && f.choice == .automatic && f.ready && f.method == .automatic)
    }

    @Test func ownOnesNeedBothFields() throws {
        for (l, m, works) in [("", "", false), ("abc", " ", false), ("\n", "def", false), ("abc", "def", true)] {
            let f = try withIDs(l, m)
            #expect(f.ready == works, "\(l) \(m)")
        }
        #expect(try withIDs().method == .own(reading: "abc", merging: "def"))
    }

    @Test func anotherAddressResetsEverything() throws {
        var f = try withIDs()
        f.failed(Mishap(), try f.go())
        f.address = "git.test"
        #expect(f.checked && f.error != nil)
        f.address = "git.tes"
        #expect(!f.checked && !f.showsChoice && f.choice == .automatic && f.readingID.isEmpty && f.mergingID.isEmpty && f.error == nil && f.method == nil)
    }

    /// An answer about an address that is no longer there does not count.
    @Test func lateAnswerDoesNotCount() throws {
        var f = SignInForm(address: "old.test")
        let old = try f.go()
        f.address = "new.test"
        #expect(f.ready)
        let new = try f.go()
        f.found(true, old)
        f.failed(Mishap(), old)
        f.finished(old)
        #expect(f.running && !f.checked && f.error == nil)
        f.found(false, new)
        #expect(!f.running && f.showsChoice)
    }

    /// While checking: no network, broken file, wrong address. No choice appears.
    @Test func checkingFails() throws {
        for e in [URLError(.notConnectedToInternet), SignInError.fileBroken, SignInError.invalidAddress, FetchError.http(502)] as [any Error] {
            var f = SignInForm(address: "git.test")
            f.failed(e, try f.go())
            #expect(!f.checked && !f.showsChoice && f.field == .address && f.error != nil && f.ready)
            _ = try f.go()
            #expect(f.error == nil)
        }
    }

    @Test func fileDoesNotFitWhenSigningIn() throws {
        for present in [true, false] {
            var f = try checked(present)
            f.failed(SignInError.fileBroken, try f.go())
            // Not silently to "Automatic": The file has to be right first.
            #expect(!f.checked && !f.showsChoice && f.field == .address)
        }
    }

    @Test func fileIsGoneWhenSigningIn() throws {
        var f = try checked(true)
        f.failed(SignInError.noLongerConfigured, try f.go())
        #expect(f.showsChoice && f.method == .automatic && f.error == nil && f.ready)
    }

    @Test func automaticDoesNotWorkHere() throws {
        var f = try checked(false)
        f.failed(SignInError.appMissing(.giteaApp), try f.go())
        #expect(f.choice == .own && f.showsChoice && !f.ready && f.field == .choice && f.error as? SignInError == .appMissing(.giteaApp))
        f.choice = .automatic
        #expect(f.error == nil && f.ready)
    }

    @Test func theErrorIsAtTheRightField() throws {
        for (id, field) in [("abc", SignInForm.Field.readingID), ("def", .mergingID)] {
            for e in [SignInError.appMissing(.own(id)), .confidential(.own(id)), .redirectMissing(.own(id))] {
                var f = try withIDs(" ABC", "Def ")
                f.failed(e, try f.go())
                #expect(f.field == field && f.showsChoice && f.choice == .own)
                // Whoever changes something no longer sees the old error.
                f.mergingID += "x"
                #expect(f.error == nil && f.field == nil)
            }
        }
        for (l, m, field) in [("abc", "ABC", SignInForm.Field.mergingID), ("b757811a-05c8-4c76-8d74-a5ee3d2073f2", "def", .readingID), ("abc", "a4792ccc-144e-407e-86c9-5e7d8d9c3269", .mergingID)] {
            var f = try withIDs(l, m)
            f.failed(SignInError.notYourOwn, try f.go())
            #expect(f.field == field)
        }
        // Everything else concerns no single field.
        for e in [SignInError.oauthOff, .tooManyScopes] {
            var f = try withIDs()
            f.failed(e, try f.go())
            #expect(f.field == .address && f.showsChoice && f.readingID == "abc")
        }
    }

    /// When signing in again: When does the same button still help, when only another choice at the start?
    @Test func remedyWhenSigningInAgain() {
        let id = OAuthApp.own("abc")
        for e in [SignInError.signInAgain, .fileBroken, .oauthOff, .portUnavailable, .wrongRedirect, .accountUnknown] { #expect(e.remedy == .signInAgain, "\(e)") }
        for e in [SignInError.tooManyScopes, .missingScopes, .otherScopes(.giteaApp), .confidential(id), .redirectMissing(id)] { #expect(e.remedy == .alsoStart, "\(e)") }
        for e in [SignInError.appMissing(id), .appMissing(.giteaApp), .notYourOwn, .noLongerConfigured] { #expect(e.remedy == .onlyStart, "\(e)") }
    }

    /// Someone closes the window: Everything stays as it is.
    @Test func canceled() throws {
        var f = try withIDs()
        f.finished(try f.go())
        #expect(!f.running && f.ready && f.error == nil && f.method == .own(reading: "abc", merging: "def"))
    }
}
