//! What whoever runs the notifier can set. A value it does not understand stops it: otherwise a typo would only be noticed once a notification is missing.

use crate::{
    problem::Problem,
    rules::notifying::Reason,
    server::{self, Server},
    settings::{Choice, LabelFilter, ReasonChoice, RepoLevel},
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
    pub ntfy: NtfyOptions,
}

/// Only for the way through ntfy. Otherwise the app has all of this.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct NtfyOptions {
    pub gitea: Option<Server>,
    pub details: Details,
    pub choice: Choice,
    /// One that someone has set.
    pub first: Option<&'static str>,
}
/// What ntfy gets to read.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum Details {
    /// Only that something is waiting.
    #[default]
    Neutral,
    Full,
}

impl NtfyOptions {
    fn read(value: impl Fn(&str) -> Option<String>) -> Result<Self, Problem> {
        let bad = |name, expected| Problem::BadSetting { name, expected };
        let list = |text: String| text.split(',').map(|p| p.trim().to_owned()).filter(|p| !p.is_empty()).collect::<Vec<_>>();
        let mut o = Self { first: ["GITEA_URL", "DETAILS", "EVENTS", "REPOS", "AUTOMERGE_LABELS"].into_iter().find(|n| value(n).is_some()), ..Self::default() };
        if let Some(v) = value("GITEA_URL") {
            o.gitea = Some(Server::parse(&v).ok_or(bad("GITEA_URL", "an address like https://git.example.com"))?);
        }
        o.details = match value("DETAILS").as_deref() {
            None | Some("neutral") => Details::Neutral,
            Some("full") => Details::Full,
            _ => return Err(bad("DETAILS", "neutral or full")),
        };
        if let Some(events) = value("EVENTS").map(list) {
            let all = [("ready", Reason::Ready), ("failed", Reason::Red), ("new", Reason::New)];
            if events.is_empty() || events.iter().any(|e| !all.iter().any(|(name, _)| name == e)) {
                return Err(bad("EVENTS", "one or more of ready, failed and new, with commas in between"));
            }
            let choice = |name: &str| ReasonChoice { is_on: events.iter().any(|e| e == name), labels: LabelFilter::default(), delay: 0 };
            o.choice.reasons = all.iter().map(|(name, reason)| (reason.key().to_owned(), choice(name))).collect();
        }
        for entry in value("REPOS").map(list).unwrap_or_default() {
            let level = entry.split_once('=').and_then(|(repo, level)| {
                let level = match level.trim() {
                    "all" => RepoLevel::All,
                    "mine" => RepoLevel::Mine,
                    "hidden" => RepoLevel::Hidden,
                    _ => return None,
                };
                let is_name = |n: &str| !n.is_empty() && n.bytes().all(|b| b.is_ascii_alphanumeric() || b"-_.".contains(&b));
                repo.trim().split_once('/').filter(|(owner, name)| is_name(owner) && is_name(name)).map(|_| (repo.trim().to_owned(), level))
            });
            o.choice.repo_levels.extend([level.ok_or(bad("REPOS", "a list like owner/a=hidden, owner/b=mine, owner/c=all"))?]);
        }
        o.choice.automatic_labels = value("AUTOMERGE_LABELS").map(list).unwrap_or_default().into_iter().collect();
        Ok(o)
    }
}

impl Config {
    pub fn read(environment: impl Fn(&str) -> Option<String>) -> Result<Self, Problem> {
        // Compose passes on an empty value if someone leaves it out there.
        let value = |name: &str| environment(name).map(|v| v.trim().to_owned()).filter(|v| !v.is_empty());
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
            ntfy: NtfyOptions::read(value)?,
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
                state: "/state".into(),
                ntfy: NtfyOptions::default()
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
            ntfy: NtfyOptions::default(),
        };
        assert_eq!(c.unwrap(), expected);
    }

    #[test]
    fn for_ntfy() {
        let o = read(&[
            ("DETAILS", "full"),
            ("EVENTS", "failed, new,"),
            ("REPOS", "a/b = hidden,c/d.e=mine\n, f/g=all"),
            ("AUTOMERGE_LABELS", "auto merge, x"),
            ("GITEA_URL", "https://Git.test/"),
        ]);
        let o = o.unwrap().ntfy;
        assert_eq!((o.gitea.unwrap().base.as_str(), o.details, o.first), ("https://git.test", Details::Full, Some("GITEA_URL")));
        assert_eq!(o.choice.reasons.iter().map(|(k, r)| (k.as_str(), r.is_on)).collect::<Vec<_>>(), [("new", true), ("ready", false), ("red", true)]);
        let levels = [("a/b", RepoLevel::Hidden), ("c/d.e", RepoLevel::Mine), ("f/g", RepoLevel::All)];
        assert_eq!(o.choice.repo_levels, levels.map(|(n, l)| (n.to_owned(), l)).into());
        assert_eq!(o.choice.automatic_labels, ["auto merge".to_owned(), "x".to_owned()].into());
        assert_eq!(read(&[("REPOS", "a/b=all")]).unwrap().ntfy.first, Some("REPOS"));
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
            ("GITEA_URL", "http://git.test"),
            ("GITEA_URL", "https://git.test/git"),
            ("DETAILS", "Everything"),
            ("EVENTS", "ready, merged"),
            ("EVENTS", ", ,"),
            ("REPOS", "a/b"),
            ("REPOS", "web=hidden"),
            ("REPOS", "a/b/c=hidden"),
            ("REPOS", "a/b=off"),
        ] {
            let text = read(&[(name, value)]).unwrap_err().text();
            assert!(text.contains(name) && !text.contains(value), "{text}");
        }
    }
}
