//! Through a ntfy server, for people without LGTM. What to report is in `compose.yaml`, because there is no app to choose it in. Nothing is encrypted here:
//! whoever runs the server can read it.

use crate::{
    authorities::Authorities,
    channel::{Chosen, Delivery, Log, Message, Sending},
    config::{Details, NtfyOptions},
    date::Date,
    http::{Answer, Client, Failure},
    json,
    keys::{base64_standard, base64url, derived_key, redacted, sha256},
    memory::{Keeper, NtfyMemory, Told},
    message::Checks,
    problem::Problem,
    rules::notifying::{Due, Reason},
    server::Server,
};
use serde::{Deserialize, Serialize};
use unicode_segmentation::UnicodeSegmentation;
use ureq::http::Method;

/// Where the notifications go. On a server without accounts, whoever knows it can read and send them.
#[derive(Clone, PartialEq, Eq)]
pub struct Topic {
    server: String,
    name: String,
}
redacted!(Topic);

impl Topic {
    /// "https://ntfy.sh/my-topic", the way the ntfy app shows it. Only https.
    pub fn parse(text: &str) -> Option<Self> {
        let (server, name) = text.trim().trim_end_matches('/').rsplit_once('/')?;
        let is_name = (1..=64).contains(&name.len()) && name.bytes().all(|b| b.is_ascii_alphanumeric() || b"-_".contains(&b));
        is_name.then_some(Self { server: Server::parse(server)?.base, name: name.to_owned() })
    }
    /// Tells whether it is still the same one, without revealing it.
    pub fn fingerprint(&self) -> String {
        base64url(sha256(format!("{}/{}", self.server, self.name).as_bytes()))
    }
}

/// The whole header.
#[derive(Clone, PartialEq, Eq)]
pub struct Login(String);
redacted!(Login);

impl Login {
    /// An access token, or a name and a password with a colon in between.
    pub fn parse(text: &str) -> Option<Self> {
        let text = Some(text.trim()).filter(|t| !t.contains(char::is_control))?;
        match text.split_once(':') {
            Some((name, password)) if !name.is_empty() && !password.is_empty() => Some(Self(format!("Basic {}", base64_standard(text.as_bytes())))),
            None if text.starts_with("tk_") && text.bytes().all(|b| b.is_ascii_graphic()) => Some(Self(format!("Bearer {text}"))),
            _ => None,
        }
    }
}

const HOUR: f64 = 3600.0;
const DAY: f64 = 86_400.0;
/// In bytes. ntfy turns a message of more than 4,096 into a file.
const LONGEST: usize = 1000;

struct Text {
    title: String,
    message: String,
    /// Opens when someone taps on it.
    link: Option<String>,
}
impl Text {
    fn new(title: &str, message: &str) -> Self {
        Self { title: title.into(), message: message.into(), link: None }
    }
    fn with(self, link: String) -> Self {
        Self { link: Some(link), ..self }
    }
}

pub struct NtfyChannel {
    pub gitea: Server,
    topic: Topic,
    login: Option<Login>,
    options: NtfyOptions,
    client: Client,
    log: Log,
    /// Why the last attempt failed. `None`: it did not.
    trouble: Option<Problem>,
    wait_until: Option<Date>,
    failures: u32,
}

impl NtfyChannel {
    pub fn new(
        topic: Topic,
        login: Option<Login>,
        gitea: Server,
        options: NtfyOptions,
        authorities: &Authorities,
        environment: impl Fn(&str) -> Option<String>,
        log: Log,
    ) -> Result<Self, Problem> {
        let client = Client::new(&topic.server, authorities, environment).map_err(|f| failed(f).0)?;
        Ok(Self { gitea, topic, login, options, client, log, trouble: None, wait_until: None, failures: 0 })
    }
    pub fn is_for(&self, topic: &Topic, login: Option<&Login>) -> bool {
        self.topic == *topic && self.login.as_ref() == login
    }
    pub fn trouble(&self) -> Option<&Problem> {
        self.trouble.as_ref()
    }

    /// Always the same, but only while ntfy takes something. Otherwise the pull requests stay as they are, and what still applies later is sent then.
    pub fn choice(&mut self, keeper: &mut Keeper, now: Date) -> Chosen {
        if let Some(p) = self.trouble.clone().filter(|_| self.wait_until.is_some_and(|t| now < t)) {
            return Chosen::Unavailable(p);
        }
        // Only a notification shows whether someone has solved it.
        if keeper.memory.ntfy.as_ref().is_some_and(|n| n.is_broken) {
            self.trouble = None;
            self.send(&Text::new("ntfy works", "lgtm-notifier can send notifications to this topic."), "works", keeper, now);
        } else if self.trouble.is_some() {
            self.ask_for_health(now);
        }
        self.trouble.clone().map_or_else(|| Chosen::Ready(self.options.choice.clone(), Sending::On), Chosen::Unavailable)
    }

    pub fn deliver(&mut self, m: Message, keeper: &mut Keeper, now: Date) -> Delivery {
        let is_full = self.options.details == Details::Full;
        let list = format!("{}/pulls", self.gitea.base);
        match m {
            Message::Pull(d) if is_full => {
                let link = format!("{}/{}/pulls/{}", self.gitea.base, d.repo, d.number);
                self.send(&full(d).with(link), &format!("{} {}", d.id.to_lowercase(), d.reason.key()), keeper, now)
            }
            // The link leads to the list, because the address of a pull request says which one it is.
            Message::Pull(d) => {
                let text = Text::new("LGTM", if d.is_new { "A new pull request is waiting for you." } else { "A pull request is waiting for you." }).with(list);
                self.send(&text, &format!("{} {}", d.id.to_lowercase(), d.reason.key()), keeper, now)
            }
            Message::Several(n) => {
                let number = if is_full { n.to_string() } else { "Several".into() };
                self.send(&Text::new("LGTM", &format!("{number} pull requests are waiting for you.")).with(list), "several", keeper, now)
            }
            Message::SetUp if keeper.memory.ntfy.as_ref().is_some_and(|n| n.welcomed) => Delivery::Dropped,
            Message::SetUp => {
                let d = self.send(&Text::new("Notifications ready", "You will hear about pull requests here."), "set-up", keeper, now);
                if d != Delivery::Later {
                    remember(keeper, |n| n.welcomed = true);
                }
                d
            }
            // `report` says it, and says more.
            Message::AccessTrouble => Delivery::Dropped,
        }
    }

    /// There is no app that shows what is wrong, so it comes as a notification: at once, or after an hour if it may pass on its own. Then once a day.
    pub fn report(&mut self, problem: Option<&Problem>, keeper: &mut Keeper, now: Date) {
        if self.trouble.is_some() {
            return;
        }
        let told = keeper.memory.ntfy.as_ref().and_then(|n| n.told);
        match (problem, told) {
            (Some(p), told) => {
                let mut t = told.unwrap_or(Told { since: now, last: None });
                let is_due = t.last.map_or(p.needs_someone() || now - t.since >= HOUR, |last| now - last >= DAY);
                if is_due && self.send(&Text::new("lgtm-notifier has a problem", &p.text()), "problem", keeper, now) != Delivery::Later {
                    t.last = Some(now);
                }
                if told != Some(t) {
                    remember(keeper, |n| n.told = Some(t));
                }
            }
            (None, Some(t)) => {
                if t.last.is_none() || self.send(&Text::new("lgtm-notifier", "Works again."), "problem", keeper, now) != Delivery::Later {
                    remember(keeper, |n| n.told = None);
                }
            }
            (None, None) => {}
        }
    }

    // The server

    /// With the same `subject`, a later one replaces the earlier one, where the ntfy app can do that.
    fn send(&mut self, text: &Text, subject: &str, keeper: &mut Keeper, now: Date) -> Delivery {
        #[derive(Serialize)]
        struct Raw<'a> {
            topic: &'a str,
            title: String,
            message: String,
            #[serde(skip_serializing_if = "Option::is_none")]
            click: Option<&'a str>,
            sequence_id: String,
        }
        let Some(key) = keeper.memory.ntfy.as_ref().filter(|_| self.trouble.is_none()).map(|n| n.key.id()) else { return Delivery::Later };
        // The server sees the value, so it must not say what it is about.
        let sequence_id = base64url(derived_key(&key, &format!("lgtm/ntfy/v1/{subject}")));
        let body =
            json::sorted(&Raw { topic: &self.topic.name, title: tidy(&text.title, LONGEST), message: tidy(&text.message, LONGEST), click: text.link.as_deref(), sequence_id });
        let mut headers = vec![("Content-Type", "application/json")];
        headers.extend(self.login.as_ref().map(|l| ("Authorization", l.0.as_str())));
        // To the server and not to the topic, so that the topic does not end up in access logs.
        let result = self.client.send(Method::POST, "/", &headers, Some(&body)).map_err(failed).and_then(|a| judged(&a, now));
        match result {
            Ok(d) => {
                if d == Delivery::Dropped {
                    (self.log)("A notification could not be sent, and it would not work later either. Please report this.");
                }
                self.failures = 0;
                if keeper.memory.ntfy.as_ref().is_some_and(|n| n.is_broken) {
                    remember(keeper, |n| n.is_broken = false);
                }
                d
            }
            Err((p, after)) => {
                if p.needs_someone() {
                    remember(keeper, |n| n.is_broken = true);
                }
                self.fail(p, after, now);
                Delivery::Later
            }
        }
    }
    /// Without sending anything.
    fn ask_for_health(&mut self, now: Date) {
        #[derive(Deserialize)]
        struct Health {
            healthy: bool,
        }
        let result = self.client.get("/v1/health", &[]).map_err(failed).and_then(|a| match a.status {
            200 if serde_json::from_slice::<Health>(&a.body).is_ok_and(|h| h.healthy) => Ok(()),
            _ => Err((Problem::NtfyUnreachable(format!("HTTP {}", a.status)), None)),
        });
        match result {
            // Not `failures`: it may be healthy and still take nothing.
            Ok(()) => self.trouble = None,
            Err((p, after)) => self.fail(p, after, now),
        }
    }
    fn fail(&mut self, p: Problem, after: Option<f64>, now: Date) {
        let usual = if p.needs_someone() { HOUR } else { f64::from(60 << self.failures.min(4)).min(900.0) };
        self.wait_until = Some(now + after.map_or(usual, |a| a.clamp(usual, DAY)));
        self.failures += 1;
        self.trouble = Some(p);
    }
}

type Failed = (Problem, Option<f64>);

fn failed(f: Failure) -> Failed {
    let p = match f {
        Failure::Unreachable(why) => Problem::NtfyUnreachable(why.into()),
        Failure::Certificate | Failure::WrongName => Problem::NtfyCertificate,
        Failure::TooLarge => Problem::NotNtfy,
    };
    (p, None)
}
/// Only what ntfy itself says counts. A login page in front of it answers with 200 as well.
fn judged(a: &Answer, now: Date) -> Result<Delivery, Failed> {
    #[derive(Default, Deserialize)]
    #[serde(default)]
    struct Said {
        event: String,
        /// Its own numbers for what is wrong.
        code: u32,
    }
    let said: Said = serde_json::from_slice(&a.body).unwrap_or_default();
    match (a.status, said.code) {
        (200, _) if said.event == "message" => Ok(Delivery::Accepted),
        (401 | 403, _) => Err((Problem::NtfyRefused, None)),
        (429 | 500.., _) => {
            let why = if a.status == 429 { "it takes no more messages right now".into() } else { format!("HTTP {}", a.status) };
            let after = a.header("Retry-After").and_then(|h| h.trim().parse().ok().or_else(|| Date::read_http(h.trim()).map(|d| d - now)));
            Err((Problem::NtfyUnreachable(why), after))
        }
        // Some names are taken by its own pages.
        (400, 40009 | 40010) => Err((Problem::BadNtfyUrl, None)),
        (400..500, 40000..) if a.status != 404 => Ok(Delivery::Dropped),
        _ => Err((Problem::NotNtfy, None)),
    }
}

/// If it cannot be written, it stays in memory anyway. The next look says so.
fn remember(keeper: &mut Keeper, f: impl Fn(&mut NtfyMemory)) {
    let _ = keeper.change(|m| m.ntfy.iter_mut().for_each(f));
}

fn full(d: &Due) -> Text {
    let what = match d.reason {
        Reason::Ready if d.is_new => "New and ready to merge",
        Reason::Ready => "Ready to merge",
        Reason::Red => "Checks failed",
        Reason::New => "New pull request",
    };
    let checks = match &d.checks {
        Some(Checks::None) => "\nNo checks".into(),
        Some(Checks::Green) => "\nChecks passed".into(),
        Some(Checks::AllSkipped) => "\nAll checks skipped".into(),
        Some(Checks::Failed(name)) => format!("\nFailed: {}", tidy(name, LONGEST / 5)),
        Some(Checks::SeveralFailed(n)) => format!("\n{n} checks failed"),
        None => String::new(),
    };
    Text::new(&format!("{what}: {}#{}", d.repo, d.number), &format!("{}{checks}", tidy(&d.title, LONGEST / 2)))
}
/// Short enough, and never cut in the middle of a character.
fn tidy(s: &str, longest: usize) -> String {
    let clean: String = s.chars().filter(|c| *c == '\n' || !c.is_control()).collect();
    if clean.len() <= longest {
        return clean;
    }
    let end = clean.grapheme_indices(true).map(|(i, g)| i + g.len()).take_while(|end| *end <= longest - "…".len()).last().unwrap_or(0);
    format!("{}…", &clean[..end])
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn topics() {
        for (text, server) in
            [("https://ntfy.sh/my-topic", "https://ntfy.sh"), (" https://ntfy.example.com:8443/A_1/ \n", "https://ntfy.example.com:8443"), ("ntfy.sh/my-topic", "https://ntfy.sh")]
        {
            assert_eq!(Topic::parse(text).unwrap().server, server);
        }
        let long = format!("https://ntfy.sh/{}", "a".repeat(65));
        for text in [
            "",
            "my-topic",
            "https://ntfy.sh",
            "https://ntfy.sh/",
            "http://ntfy.sh/a",
            "https://ntfy.sh/a/b",
            "https://ntfy.sh/a?auth=x",
            "https://ntfy.sh/ä",
            "https://a:b@localhost/a",
            &long,
        ] {
            assert!(Topic::parse(text).is_none(), "{text}");
        }
        assert_eq!(format!("{:?}", Topic::parse("ntfy.sh/secret").unwrap()), "***");
    }

    #[test]
    fn logins() {
        assert_eq!(Login::parse(" tk_abc\n").unwrap().0, "Bearer tk_abc");
        // A password may contain almost anything, also another colon.
        assert_eq!(Login::parse("phil:a b:ü").unwrap().0, format!("Basic {}", base64_standard("phil:a b:ü".as_bytes())));
        for text in ["", "secret", "tk_a b", "tk_a\ntk_b", ":a", "phil:", "phil:a\nb"] {
            assert!(Login::parse(text).is_none(), "{text}");
        }
        assert_eq!(format!("{:?}", Login::parse("tk_abc").unwrap()), "***");
    }

    #[test]
    fn long_and_strange_texts() {
        assert_eq!(tidy("a\u{7}b\r\nc", 9), "ab\nc");
        let long = tidy(&"👨‍👩‍👧".repeat(100), LONGEST);
        assert!(long.len() <= LONGEST && long.trim_end_matches('…').graphemes(true).all(|g| g == "👨‍👩‍👧"));
    }
}
