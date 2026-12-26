use crate::{
    json,
    keys::{base64url, derived_key, from_base64url, redacted, sha256},
};
use serde::{Deserialize, Serialize};

/// Whoever knows it can send something to this iPhone.
#[derive(Clone, PartialEq, Eq)]
pub struct DeliveryAddress([u8; 32]);
redacted!(DeliveryAddress);

impl DeliveryAddress {
    pub fn parse(text: &str) -> Option<Self> {
        Some(Self(from_base64url(text.strip_prefix("pra_")?)?.try_into().ok()?))
    }
    pub fn text(&self) -> String {
        format!("pra_{}", base64url(self.0))
    }
}

/// Everything the notifier has to know about an iPhone, in one line. No access to Gitea. Whoever has it can send notifications to that iPhone.
#[derive(Clone, PartialEq, Eq)]
pub struct SetupCode {
    pub relay: String,
    /// Only this says which Gitea is meant. If the address came through the relay later, someone could redirect the read access.
    pub gitea: String,
    pub address: DeliveryAddress,
    /// For what is stored at the relay.
    pub slot_key: [u8; 32],
    /// Tells whether the settings really come from the app.
    pub verify_key: [u8; 32],
}
redacted!(SetupCode);

const PREFIX: &str = "lgtm-notifier://1/";

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Raw {
    address: String,
    gitea: String,
    relay: String,
    slot_key: String,
    verify_key: String,
}

impl SetupCode {
    pub fn parse(text: &str) -> Option<Self> {
        let raw: Raw = serde_json::from_slice(&from_base64url(text.trim().strip_prefix(PREFIX)?)?).ok()?;
        Some(Self {
            address: DeliveryAddress::parse(&raw.address)?,
            slot_key: from_base64url(&raw.slot_key)?.try_into().ok()?,
            verify_key: from_base64url(&raw.verify_key)?.try_into().ok()?,
            relay: raw.relay,
            gitea: raw.gitea,
        })
    }

    /// The way the app writes it.
    pub fn text(&self) -> String {
        let raw =
            Raw { address: self.address.text(), gitea: self.gitea.clone(), relay: self.relay.clone(), slot_key: base64url(self.slot_key), verify_key: base64url(self.verify_key) };
        format!("{PREFIX}{}", base64url(json::sorted(&raw)))
    }

    /// Tells whether it is still the same code, without revealing it. It is in the memory, so the Swift notifier has to arrive at the same one.
    pub fn fingerprint(&self) -> String {
        base64url(sha256(self.text().as_bytes()))
    }

    /// Notifications with the same value replace each other. Relay and Apple see it, so it must not say what it is about. Two notifiers with the same code
    /// arrive at the same one.
    pub fn collapse_id(&self, subject: &str) -> String {
        base64url(derived_key(&self.slot_key, &format!("lgtm/collapse/v1/{subject}")))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn code() -> serde_json::Value {
        json!({"relay": "push.test", "gitea": "git.example", "address": format!("pra_{}", base64url([5; 32])),
            "slotKey": base64url([3; 32]), "verifyKey": base64url([4; 32])})
    }
    fn written(v: &serde_json::Value) -> String {
        format!("{PREFIX}{}", base64url(v.to_string()))
    }

    #[test]
    fn there_and_back() {
        let c = SetupCode::parse(&format!(" {}\r\n", written(&code()))).unwrap();
        assert_eq!((c.relay.as_str(), c.gitea.as_str(), c.slot_key, c.verify_key), ("push.test", "git.example", [3; 32], [4; 32]));
        assert_eq!(c.text(), written(&code()));
        assert_eq!(format!("{c:?} {:?}", c.address), "*** ***");
    }

    /// The order of the fields and additions change nothing about which code it is.
    #[test]
    fn the_fingerprint_belongs_to_the_content() {
        let mut more = code();
        more["new"] = json!(1);
        assert_eq!(SetupCode::parse(&written(&more)).unwrap().fingerprint(), SetupCode::parse(&written(&code())).unwrap().fingerprint());
        more["gitea"] = json!("git.other");
        assert_ne!(SetupCode::parse(&written(&more)).unwrap().fingerprint(), SetupCode::parse(&written(&code())).unwrap().fingerprint());
    }

    #[test]
    fn incomplete() {
        let whole = written(&code());
        for bad in ["", "lgtm-notifier://1/", &whole[..whole.len() - 9], &whole.replace("//1/", "//2/"), &format!("{whole}="), &whole[4..]] {
            assert!(SetupCode::parse(bad).is_none(), "{bad}");
        }
        for (k, v) in [("address", json!("pra_AAAA")), ("address", json!(base64url([5; 32]))), ("slotKey", json!("AAAA")), ("verifyKey", json!(null)), ("relay", json!(1))] {
            let mut c = code();
            c[k] = v;
            assert!(SetupCode::parse(&written(&c)).is_none(), "{k}");
        }
    }
}
