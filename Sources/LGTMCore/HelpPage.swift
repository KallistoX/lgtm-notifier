import Foundation

/// The help on the web, with nothing about the server or the user in the address. The text lives in `website/`.
public enum HelpPage {
    /// `language`: the one the app is running in. English is the default on the website.
    public static func url(_ language: String?) -> URL {
        URL(string: "https://lgtm.kallisto-app.de" + (language == "de" ? "/de/docs" : "/docs"))!
    }
}
