//! What whoever runs the notifier can set. A value it does not understand stops it: otherwise a typo would only be noticed once a notification is missing.

use crate::{
    problem::Problem,
    server::{self, Server},
};
use std::path::PathBuf;

/// The one the app uses.
const RELAY: &str = "push.kallisto-app.de";

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Config {
    /// Seconds between two looks at Gitea.
    pub interval: i64,
    /// Another way to Gitea, for example inside the same container network.
    pub internal_address: Option<String>,
    /// Another certificate authority, in addition to the usual ones.
    pub ca_file: Option<PathBuf>,
    /// Only for pairing. After that, the one from the setup code counts.
    pub relay: Server,
    pub secrets: PathBuf,
    pub state: PathBuf,
}

impl Config {
    pub fn read(environment: impl Fn(&str) -> Option<String>) -> Result<Self, Problem> {
        // Compose passes on an empty value if someone leaves it out there.
        let value = |name| environment(name).map(|v| v.trim().to_owned()).filter(|v| !v.is_empty());
        let interval = value("CHECK_EVERY").map(|v| {
            // The relay allows ten requests a minute, and the app expects to hear from the notifier every hour.
            let seconds = v.parse().ok().filter(|n| (15..=1800).contains(n));
            seconds.ok_or(Problem::BadSetting { name: "CHECK_EVERY", expected: "a number of seconds from 15 to 1800" })
        });
        let internal_address = value("GITEA_INTERNAL_URL").map(|v| {
            let expected = "an address like http://gitea:3000";
            server::internal_address(&v).ok_or(Problem::BadSetting { name: "GITEA_INTERNAL_URL", expected })
        });
        let relay = Server::parse(&value("RELAY").unwrap_or_else(|| RELAY.into())).ok_or(Problem::BadSetting { name: "RELAY", expected: "a name like push.example.com" })?;
        Ok(Self {
            relay,
            interval: interval.transpose()?.unwrap_or(60),
            internal_address: internal_address.transpose()?,
            ca_file: value("CA_FILE").map(PathBuf::from),
            secrets: value("SECRETS_FOLDER").unwrap_or_else(|| "/secrets".into()).into(),
            state: value("STATE_FOLDER").unwrap_or_else(|| "/state".into()).into(),
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn read(set: &[(&str, &str)]) -> Result<Config, Problem> {
        Config::read(|n| set.iter().find(|(k, _)| *k == n).map(|(_, v)| v.to_string()))
    }

    #[test]
    fn defaults() {
        let c = read(&[("PATH", "/bin"), ("CHECK_EVERY", " "), ("GITEA_INTERNAL_URL", "")]).unwrap();
        assert_eq!(
            c,
            Config {
                relay: Server::parse("push.kallisto-app.de").unwrap(),
                interval: 60,
                internal_address: None,
                ca_file: None,
                secrets: "/secrets".into(),
                state: "/state".into()
            }
        );
    }

    #[test]
    fn values() {
        let c = read(&[
            ("CHECK_EVERY", "120"),
            ("GITEA_INTERNAL_URL", "http://gitea:3000/git/"),
            ("CA_FILE", " /ca.pem "),
            ("SECRETS_FOLDER", "/a"),
            ("STATE_FOLDER", "/b"),
            ("RELAY", "relay.test:8443"),
        ]);
        let expected = Config {
            relay: Server::parse("relay.test:8443").unwrap(),
            interval: 120,
            internal_address: Some("http://gitea:3000/git".into()),
            ca_file: Some("/ca.pem".into()),
            secrets: "/a".into(),
            state: "/b".into(),
        };
        assert_eq!(c.unwrap(), expected);
    }

    /// Names the setting, but not its value: there could be a password in it.
    #[test]
    fn rejects() {
        for (name, value) in [
            ("CHECK_EVERY", "1m"),
            ("CHECK_EVERY", "7"),
            ("CHECK_EVERY", "99999"),
            ("GITEA_INTERNAL_URL", "gitea:3001"),
            ("GITEA_INTERNAL_URL", "http://a:b@c"),
            ("RELAY", "http://relay.test"),
        ] {
            let text = read(&[(name, value)]).unwrap_err().text();
            assert!(text.contains(name) && !text.contains(value), "{text}");
        }
    }
}
