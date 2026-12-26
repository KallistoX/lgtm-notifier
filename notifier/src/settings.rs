//! What someone has chosen on the iPhone.

use crate::{
    json::{self, entries, named, text, whole},
    keys::from_base64_standard,
    setup_code::SetupCode,
    slot::{Slot, SlotError},
};
use serde::{Serialize, Serializer};
use serde_json::Value;
use std::collections::{BTreeMap, BTreeSet};

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum FilterKind {
    #[default]
    All,
    Only,
    Except,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize)]
pub struct LabelFilter {
    pub kind: FilterKind,
    pub labels: BTreeSet<String>,
    /// Treats "has no label at all" like one more label.
    pub unlabeled: bool,
}
impl LabelFilter {
    fn read(v: &Value) -> Option<Self> {
        // An unknown kind makes the whole filter void. Its labels would mean something else.
        let kind = match v["kind"].as_str()? {
            "all" => FilterKind::All,
            "only" => FilterKind::Only,
            "except" => FilterKind::Except,
            _ => return None,
        };
        Some(Self { kind, labels: entries(&v["labels"], text), unlabeled: v["unlabeled"].as_bool().unwrap_or(false) })
    }
}

/// The settings for one reason.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ReasonChoice {
    pub is_on: bool,
    pub labels: LabelFilter,
    /// In minutes.
    pub delay: i64,
}
impl ReasonChoice {
    fn read(v: &Value) -> Option<Self> {
        Some(Self { is_on: v["isOn"].as_bool()?, labels: LabelFilter::read(&v["labels"]).unwrap_or_default(), delay: whole(&v["delay"]).unwrap_or(0) })
    }
}

/// What someone wants to see from a repository.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum RepoLevel {
    All,
    /// Opened by the user, assigned to them or waiting for their review, also through a team.
    Mine,
    /// Missing everywhere and not loaded.
    Hidden,
}
impl RepoLevel {
    fn read(v: &Value) -> Option<Self> {
        match v.as_str()? {
            "all" => Some(Self::All),
            "mine" => Some(Self::Mine),
            "hidden" => Some(Self::Hidden),
            _ => None,
        }
    }
}

/// Where nothing is chosen, the default of this notifier applies. Which Gitea is meant is deliberately not in here, see `SetupCode::gitea`.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Choice {
    pub reasons: BTreeMap<String, ReasonChoice>,
    pub repo_levels: BTreeMap<String, RepoLevel>,
    pub even_if_hidden: BTreeSet<String>,
    /// Labels for "All clear, merges automatically".
    pub automatic_labels: BTreeSet<String>,
}
impl Choice {
    pub fn read(v: &Value) -> Option<Self> {
        v.is_object().then(|| Self {
            reasons: named(&v["reasons"], ReasonChoice::read),
            repo_levels: named(&v["repoLevels"], RepoLevel::read),
            even_if_hidden: entries(&v["evenIfHidden"], text),
            automatic_labels: entries(&v["automaticLabels"], text),
        })
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Settings {
    /// Counts up for each delivery address.
    pub number: i64,
    /// The notifications are encrypted with this.
    #[serde(serialize_with = "base64")]
    pub public_key: [u8; 32],
    pub choice: Choice,
    /// Public key of the notifier in charge. `None`: any.
    #[serde(rename = "sender", serialize_with = "base64_if_some", skip_serializing_if = "Option::is_none")]
    pub accepted: Option<Vec<u8>>,
    /// The app wrote something that this version does not know.
    #[serde(skip)]
    pub misunderstood: bool,
}

fn base64<S: Serializer>(d: &[u8; 32], s: S) -> Result<S::Ok, S::Error> {
    s.serialize_str(&crate::keys::base64_standard(d))
}
fn base64_if_some<S: Serializer>(d: &Option<Vec<u8>>, s: S) -> Result<S::Ok, S::Error> {
    s.serialize_str(&crate::keys::base64_standard(d.as_deref().unwrap_or_default()))
}

impl Settings {
    pub fn open(sealed: &[u8], code: &SetupCode) -> Result<Self, SlotError> {
        let content = Slot::Settings.open(sealed, &code.slot_key, |_| Some(code.verify_key))?;
        Self::read(&content).ok_or(SlotError::Unreadable)
    }

    /// Without a number, a key or a choice there is nothing to send.
    pub fn read(content: &[u8]) -> Option<Self> {
        let v: Value = serde_json::from_slice(content).ok()?;
        let accepted = match &v["sender"] {
            Value::Null => None,
            s => Some(from_base64_standard(s.as_str()?)?),
        };
        let mut settings = Self { number: whole(&v["number"])?, public_key: json::bytes32(&v["publicKey"])?, choice: Choice::read(&v["choice"])?, accepted, misunderstood: false };
        settings.misunderstood = !json::loses_nothing(&v, &serde_json::to_value(&settings).ok()?);
        Some(settings)
    }

    /// Another notifier must not send anything until someone accepts it in the app.
    pub fn accepts(&self, sender: &[u8; 32]) -> bool {
        self.accepted.as_deref().is_none_or(|a| a == sender)
    }

    /// `latest`: the highest number seen so far. Someone has replayed a smaller one.
    pub fn is_valid_after(&self, latest: i64) -> bool {
        self.number >= latest
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::keys::{SenderKey, base64_standard};
    use serde_json::json;

    fn whole_settings() -> Value {
        json!({"number": 3, "publicKey": base64_standard(&[2; 32]), "choice": {
            "reasons": {"red": {"isOn": true, "labels": {"kind": "except", "labels": ["Kind/Bug"], "unlabeled": true}, "delay": 15}},
            "repoLevels": {"example/infra": "hidden", "example/web": "mine"}, "evenIfHidden": ["example/infra"], "automaticLabels": ["automerge"]}})
    }
    fn read(v: &Value) -> Option<Settings> {
        Settings::read(v.to_string().as_bytes())
    }

    #[test]
    fn everything_arrives() {
        let s = read(&whole_settings()).unwrap();
        let red = &s.choice.reasons["red"];
        assert!(red.is_on && red.delay == 15 && red.labels.kind == FilterKind::Except && red.labels.labels.contains("Kind/Bug") && red.labels.unlabeled);
        assert_eq!(s.choice.repo_levels, BTreeMap::from([("example/infra".into(), RepoLevel::Hidden), ("example/web".into(), RepoLevel::Mine)]));
        assert!(s.choice.even_if_hidden.contains("example/infra") && s.choice.automatic_labels.contains("automerge"));
        assert!(s.number == 3 && s.public_key == [2; 32] && !s.misunderstood);
    }

    #[test]
    fn who_is_accepted() {
        let mut v = whole_settings();
        assert!(read(&v).unwrap().accepts(&[7; 32]));
        v["sender"] = json!(base64_standard(&[7; 32]));
        let s = read(&v).unwrap();
        assert!(s.accepts(&[7; 32]) && !s.accepts(&[8; 32]) && !s.misunderstood);
        // Rather nobody than anybody.
        v["sender"] = json!(7);
        assert!(read(&v).is_none());
        v["sender"] = json!("AAAA");
        assert!(!read(&v).unwrap().accepts(&[7; 32]));
    }

    #[test]
    fn notices_what_it_does_not_know() {
        let mut v = whole_settings();
        v["quietHours"] = json!("22-7");
        let s = read(&v).unwrap();
        assert!(s.misunderstood && s.choice == read(&whole_settings()).unwrap().choice);

        let mut v = whole_settings();
        v["choice"]["repoLevels"]["example/web"] = json!("half");
        let s = read(&v).unwrap();
        assert!(s.misunderstood && s.choice.repo_levels == BTreeMap::from([("example/infra".into(), RepoLevel::Hidden)]));

        for k in ["number", "publicKey", "choice"] {
            let mut v = whole_settings();
            v.as_object_mut().unwrap().remove(k);
            assert!(read(&v).is_none(), "{k}");
        }
        assert!(Settings::read(b"?").is_none() && Settings::read(b"[]").is_none());
    }

    /// The same as `TolerantReadingTests` in Swift.
    #[test]
    fn unknown_entries_are_skipped() {
        let c = |v: Value| Choice::read(&v).unwrap();
        // Rather one notification too many than silence.
        let w = c(json!({"reasons": {"red": {"isOn": true, "labels": {"kind": "pattern", "labels": ["x"], "unlabeled": false}, "delay": 5}}}));
        assert_eq!(w.reasons["red"], ReasonChoice { is_on: true, labels: LabelFilter::default(), delay: 5 });
        let w = c(json!({"reasons": {"red": {"isOn": true}, "new": {"delay": 5}}, "evenIfHidden": ["a/c", 7], "automaticLabels": 7}));
        assert_eq!(w.reasons, BTreeMap::from([("red".into(), ReasonChoice { is_on: true, labels: LabelFilter::default(), delay: 0 })]));
        assert!(w.even_if_hidden == BTreeSet::from(["a/c".into()]) && w.automatic_labels.is_empty());
        assert_eq!(c(json!({})), Choice::default());
        assert!(Choice::read(&json!([])).is_none());
    }

    #[test]
    fn replayed() {
        let s = read(&whole_settings()).unwrap();
        assert!(s.is_valid_after(0) && s.is_valid_after(3) && !s.is_valid_after(4));
    }

    /// Whoever has the setup code can encrypt settings, but only the app can sign them.
    #[test]
    fn only_from_the_app() {
        let app = SenderKey::new();
        let code = SetupCode {
            relay: "push.test".into(),
            gitea: "git.example".into(),
            address: crate::setup_code::DeliveryAddress::parse(&format!("pra_{}", crate::keys::base64url([5; 32]))).unwrap(),
            slot_key: [3; 32],
            verify_key: app.id(),
        };
        let seal = |key| Slot::Settings.seal(whole_settings().to_string().into_bytes(), &[3; 32], key).unwrap();
        assert_eq!(Settings::open(&seal(&app), &code).unwrap().number, 3);
        assert_eq!(Settings::open(&seal(&SenderKey::new()), &code), Err(SlotError::Unreadable));
    }
}
