//! What travels to the iPhone, encrypted: only values, no sentence. The iPhone words that in its own language.

use crate::{json, setup_code::DeliveryAddress};
use hpke::{Deserializable, OpModeS, Serializable, aead::ChaCha20Poly1305, kdf::HkdfSha256, kem::X25519HkdfSha256, single_shot_seal};
use serde::Serialize;
use unicode_segmentation::UnicodeSegmentation;

type Key = <X25519HkdfSha256 as hpke::Kem>::PublicKey;

/// The first byte. It goes up when the method or the format changes.
const FORMAT: u8 = 1;
const PURPOSE: &[u8] = b"lgtm/notification/v1";
/// All of them have the same length, otherwise it would reveal something about the title. In bytes.
pub const LENGTH: usize = 1500;

/// Without a pull request.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Notice {
    /// The test message.
    Probe,
    /// Another notifier uses the same setup code and waits until someone accepts it.
    NewSender,
    /// The first list has been read. From now on there are notifications.
    SetUp,
    /// Gitea no longer accepts the token, or it may do more or less than read. The reason is in the state.
    Access,
}
impl Notice {
    fn name(self) -> &'static str {
        match self {
            Self::Probe => "probe",
            Self::NewSender => "new-sender",
            Self::SetUp => "set-up",
            Self::Access => "access",
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Checks {
    None,
    Green,
    AllSkipped,
    /// One, with its name.
    Failed(String),
    SeveralFailed(usize),
}

/// Which pull request is meant. Everything else, the app reads from Gitea itself.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Item {
    pub server: String,
    pub repo: String,
    pub number: i64,
    pub reason: String,
    pub title: String,
    pub checks: Option<Checks>,
    /// Nobody has heard of this pull request yet, although `reason` is something else.
    pub is_new: bool,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Content {
    Notice(Notice),
    /// More than anyone wants to get one by one, for example after the notifier was accepted only days later. Leads to the list.
    Several(usize),
    Item(Item),
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MessageError {
    TooLarge,
    /// The public key from the settings is not one.
    BadKey,
}

#[derive(Default, Serialize)]
struct Raw<'a> {
    to: String,
    /// Seconds since 1970.
    at: i64,
    #[serde(skip_serializing_if = "Option::is_none")]
    notice: Option<&'a str>,
    /// Next to the notice "several". An app from before that does not know it and says that there is something new.
    #[serde(skip_serializing_if = "Option::is_none")]
    count: Option<usize>,
    #[serde(skip_serializing_if = "Option::is_none")]
    target: Option<RawTarget<'a>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    reason: Option<&'a str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    title: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    checks: Option<RawChecks>,
    /// Only if it is `true`. An app from before that does not know it and only names the reason.
    #[serde(rename = "isNew", skip_serializing_if = "Option::is_none")]
    is_new: Option<bool>,
}
#[derive(Serialize)]
struct RawTarget<'a> {
    server: &'a str,
    repo: &'a str,
    number: i64,
    kind: &'a str,
}
#[derive(Serialize)]
struct RawChecks {
    kind: &'static str,
    #[serde(skip_serializing_if = "Option::is_none")]
    name: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    count: Option<usize>,
}

impl Content {
    pub fn seal(&self, to: &DeliveryAddress, at: i64, public_key: &[u8; 32]) -> Result<Vec<u8>, MessageError> {
        let key = Key::from_bytes(public_key).map_err(|_| MessageError::BadKey)?;
        let (encapsulated, sealed) =
            single_shot_seal::<ChaCha20Poly1305, HkdfSha256, X25519HkdfSha256>(&OpModeS::Base, &key, PURPOSE, &self.plaintext(to, at)?, b"").map_err(|_| MessageError::BadKey)?;
        Ok([&[FORMAT][..], &encapsulated.to_bytes(), &sealed].concat())
    }

    pub fn plaintext(&self, to: &DeliveryAddress, at: i64) -> Result<Vec<u8>, MessageError> {
        // Whatever needs many escape characters gets longer than expected. Then shorten it further.
        for room in [400, 200, 100, 50] {
            let mut d = json::sorted(&self.raw(to, at, room));
            if d.len() <= LENGTH {
                d.resize(LENGTH, b' ');
                return Ok(d);
            }
        }
        Err(MessageError::TooLarge)
    }

    fn raw(&self, to: &DeliveryAddress, at: i64, room: usize) -> Raw<'_> {
        let raw = Raw { to: to.text(), at, ..Raw::default() };
        match self {
            Self::Notice(n) => Raw { notice: Some(n.name()), ..raw },
            Self::Several(n) => Raw { notice: Some("several"), count: Some(*n), ..raw },
            Self::Item(i) => Raw {
                target: Some(RawTarget { server: &i.server, repo: &i.repo, number: i.number, kind: "pull" }),
                reason: Some(&i.reason),
                title: Some(shortened(&i.title, room)),
                checks: i.checks.as_ref().map(|c| {
                    let (kind, name, count) = match c {
                        Checks::None => ("none", None, None),
                        Checks::Green => ("green", None, None),
                        Checks::AllSkipped => ("skipped", None, None),
                        Checks::Failed(n) => ("red", Some(shortened(n, room / 2)), None),
                        Checks::SeveralFailed(n) => ("red", None, Some(*n)),
                    };
                    RawChecks { kind, name, count }
                }),
                is_new: i.is_new.then_some(true),
                ..raw
            },
        }
    }
}

/// Never in the middle of a character, not even in an emoji made of several.
fn shortened(s: &str, bytes: usize) -> String {
    if s.len() <= bytes {
        return s.to_owned();
    }
    let mut end = 0;
    for (start, character) in s.grapheme_indices(true) {
        if start + character.len() > bytes - "…".len() {
            break;
        }
        end = start + character.len();
    }
    format!("{}…", &s[..end])
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::keys::base64url;
    use serde_json::{Value, json};

    fn address() -> DeliveryAddress {
        DeliveryAddress::parse(&format!("pra_{}", base64url([5; 32]))).unwrap()
    }
    fn item(title: &str, checks: Option<Checks>) -> Content {
        Content::Item(Item { server: "git.example".into(), repo: "example/web".into(), number: 12, reason: "red".into(), title: title.into(), checks, is_new: false })
    }
    fn read(c: &Content) -> Value {
        let d = c.plaintext(&address(), 1_798_000_000).unwrap();
        assert_eq!(d.len(), LENGTH);
        serde_json::from_slice(&d).unwrap()
    }

    #[test]
    fn words() {
        let to = address().text();
        for (n, name) in [(Notice::Probe, "probe"), (Notice::NewSender, "new-sender"), (Notice::SetUp, "set-up"), (Notice::Access, "access")] {
            assert_eq!(read(&Content::Notice(n)), json!({"to": to, "at": 1_798_000_000, "notice": name}));
        }
        assert_eq!(read(&Content::Several(9)), json!({"to": to, "at": 1_798_000_000, "notice": "several", "count": 9}));
        let target = json!({"server": "git.example", "repo": "example/web", "number": 12, "kind": "pull"});
        assert_eq!(read(&item("A", None)), json!({"to": to, "at": 1_798_000_000, "target": target, "reason": "red", "title": "A"}));
        for (c, expected) in [
            (Checks::None, json!({"kind": "none"})),
            (Checks::Green, json!({"kind": "green"})),
            (Checks::AllSkipped, json!({"kind": "skipped"})),
            (Checks::Failed("build".into()), json!({"kind": "red", "name": "build"})),
            (Checks::SeveralFailed(3), json!({"kind": "red", "count": 3})),
        ] {
            assert_eq!(read(&item("A", Some(c)))["checks"], expected);
        }
        let Content::Item(i) = item("A", None) else { unreachable!() };
        assert_eq!(read(&Content::Item(Item { is_new: true, ..i }))["isNew"], true);
    }

    #[test]
    fn shortens_between_characters() {
        assert_eq!(shortened("abcdef", 6), "abcdef");
        assert_eq!(shortened("abcdefg", 6), "abc…");
        // Four people in one emoji, 25 bytes.
        let family = "👨‍👩‍👧‍👦";
        assert_eq!(shortened(&format!("ab{family}cdefg"), 30), format!("ab{family}…"));
        assert_eq!(shortened(&format!("ab{family}cdefg"), 29), "ab…");
        // An accent of its own belongs to the letter before it.
        assert_eq!(shortened("abcde\u{301}fgh", 8), "abcd…");
        // For Swift this is one character.
        assert_eq!(shortened("abcd\r\nefgh", 8), "abcd…");
    }

    #[test]
    fn long_titles_with_many_escapes_still_fit() {
        let v = read(&item(&"\u{1}".repeat(500), Some(Checks::Failed("\"".repeat(500)))));
        assert!(v["title"].as_str().unwrap().ends_with('…') && v["title"].as_str().unwrap().len() < 200);
        let v = read(&item(&"x".repeat(500), None));
        assert_eq!(v["title"].as_str().unwrap().len(), 400);
    }

    #[test]
    fn does_not_fit() {
        let long = Content::Item(Item { server: "s".repeat(1500), repo: String::new(), number: 1, reason: String::new(), title: String::new(), checks: None, is_new: false });
        assert_eq!(long.plaintext(&address(), 0), Err(MessageError::TooLarge));
        // With this one, everything would be encrypted for everybody.
        assert_eq!(Content::Notice(Notice::Probe).seal(&address(), 0, &[0; 32]), Err(MessageError::BadKey));
    }

    #[test]
    fn never_twice_the_same() {
        let seal = || Content::Notice(Notice::Probe).seal(&address(), 0, &[9; 32]).unwrap();
        assert!(seal() != seal() && seal().len() == 1 + 32 + LENGTH + 16);
    }
}
