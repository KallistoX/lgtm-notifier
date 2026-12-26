//! Addresses that someone typed in.

use ureq::http::Uri;

/// A machine that is always reached over https.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Server {
    /// "https://git.example.com:8443"
    pub base: String,
    /// "git.example.com:8443", for the app.
    pub display: String,
}

impl Server {
    /// Takes "git.example.com" or "https://git.example.com/". Anything that gives more than host and port is a mistake.
    pub fn parse(input: &str) -> Option<Self> {
        let input = input.trim();
        let uri = parsed(&if input.contains("://") { input.to_owned() } else { format!("https://{input}") })?;
        let display = uri.port_u16().map_or_else(|| uri.host().unwrap_or_default().to_owned(), |p| format!("{}:{p}", uri.host().unwrap_or_default())).to_lowercase();
        (uri.scheme_str() == Some("https") && ["", "/"].contains(&uri.path())).then(|| Self { base: format!("https://{display}"), display })
    }
}

/// Another way to Gitea, entered by whoever runs the notifier. Only this one may use http or have a path. Without a slash at the end.
pub fn internal_address(input: &str) -> Option<String> {
    let uri = parsed(input.trim())?;
    let scheme = uri.scheme_str().filter(|s| ["http", "https"].contains(s))?;
    Some(format!("{scheme}://{}{}", uri.authority()?, uri.path().trim_end_matches('/')))
}

/// Only with a host, and without a name, a password, a query or a fragment.
fn parsed(address: &str) -> Option<Uri> {
    // `Uri` drops a fragment without a word.
    let uri: Uri = Some(address).filter(|a| !a.contains(['#', '@']))?.parse().ok()?;
    let has_host = uri.host().is_some_and(|h| !h.is_empty());
    (has_host && uri.query().is_none()).then_some(uri)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_https_from_the_code() {
        for (input, display) in [
            ("git.example", "git.example"),
            (" https://git.example/\n", "git.example"),
            ("HTTPS://Git.Example:8443", "git.example:8443"),
            ("git.example:8443/", "git.example:8443"),
            ("[2001:db8::1]:3000", "[2001:db8::1]:3000"),
        ] {
            assert_eq!(Server::parse(input), Some(Server { base: format!("https://{display}"), display: display.into() }), "{input}");
        }
        for bad in [
            "",
            " ",
            "http://git.example",
            "https://git.example/forge",
            "git.example/?a",
            "git.example#a",
            "leo@git.example",
            "https://",
            "git example",
            "ssh://git.example",
            "a:b:c",
        ] {
            assert_eq!(Server::parse(bad), None, "{bad}");
        }
    }

    #[test]
    fn the_internal_one_may_do_more() {
        for (input, address) in [
            ("http://gitea:3000", "http://gitea:3000"),
            (" http://gitea:3000/forge/ ", "http://gitea:3000/forge"),
            ("https://git.example//", "https://git.example"),
            ("HTTP://gitea", "http://gitea"),
        ] {
            assert_eq!(internal_address(input).as_deref(), Some(address), "{input}");
        }
        for bad in ["gitea:3000", "ftp://gitea", "http://", "http://a:b@gitea", "http://gitea/?x=1", "http://gitea/#x", "", "/gitea"] {
            assert_eq!(internal_address(bad), None, "{bad}");
        }
    }
}
