import Foundation
import Testing
@testable import LGTMCore

@Suite struct HelpPageTests {
    @Test func address() {
        #expect(HelpPage.url("en").absoluteString == "https://lgtm.kallisto-app.de/docs")
        #expect(HelpPage.url("de").absoluteString == "https://lgtm.kallisto-app.de/de/docs")
        // What the app cannot do does not exist on the page either.
        #expect(HelpPage.url("fr") == HelpPage.url("en") && HelpPage.url(nil) == HelpPage.url("en"))
    }
}
