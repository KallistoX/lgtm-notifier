//! What the app shows about this notifier.

use crate::{
    json,
    keys::{SenderKey, base64_standard},
    setup_code::SetupCode,
    slot::{Slot, SlotError},
};
use serde::Serialize;

/// What this notifier offers. The app draws the switches from this, so a new reason does not need a new app.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct Catalog {
    pub reasons: Vec<CatalogEntry>,
    /// All labels that exist in this Gitea.
    pub labels: Vec<String>,
}
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct CatalogEntry {
    pub key: String,
    /// The app has its own names for the reasons it knows.
    pub name: String,
    /// On as long as nobody chooses otherwise.
    pub on_by_default: bool,
}

/// Why nothing is being sent right now.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "kebab-case")]
pub enum Trouble {
    Gitea,
    Token,
    MissingScopes,
    TooManyScopes,
    PublicOnly,
    GiteaTooOld,
    Settings,
    /// The relay takes no more notifications today.
    Limit,
}

/// Its public key is in there too, but comes from the key it gets signed with.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct State {
    /// The name of the account in Gitea. `None`: It has not got through to it yet.
    pub account: Option<String>,
    /// Now, in seconds since 1970.
    pub at: i64,
    pub version: String,
    pub problem: Option<Trouble>,
    pub catalog: Option<Catalog>,
    /// Number of the settings in use. `None`: There are none yet.
    pub used_settings: Option<i64>,
    /// Not everything that was chosen in the app is known here.
    pub misunderstood: bool,
    /// Which QR code the setup code came through, see `PairingKey::mark`. An app from before that skips it.
    pub pairing: Option<String>,
}

#[derive(Serialize)]
struct Raw<'a> {
    id: String,
    at: i64,
    version: &'a str,
    misunderstood: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    account: Option<&'a str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    problem: Option<Trouble>,
    #[serde(skip_serializing_if = "Option::is_none")]
    catalog: Option<&'a Catalog>,
    #[serde(skip_serializing_if = "Option::is_none")]
    settings: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pairing: Option<&'a str>,
}

impl State {
    pub fn seal(&self, code: &SetupCode, key: &SenderKey) -> Result<Vec<u8>, SlotError> {
        Slot::State.seal(self.content(&key.id()), &code.slot_key, key)
    }
    pub fn content(&self, id: &[u8; 32]) -> Vec<u8> {
        json::sorted(&Raw {
            id: base64_standard(id),
            at: self.at,
            version: &self.version,
            misunderstood: self.misunderstood,
            account: self.account.as_deref(),
            problem: self.problem,
            catalog: self.catalog.as_ref(),
            settings: self.used_settings,
            pairing: self.pairing.as_deref(),
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The words are part of the format, see `SenderTrouble` in Swift.
    #[test]
    fn words() {
        use Trouble::*;
        let all = [Gitea, Token, MissingScopes, TooManyScopes, PublicOnly, GiteaTooOld, Settings, Limit];
        assert_eq!(serde_json::to_string(&all).unwrap(), r#"["gitea","token","missing-scopes","too-many-scopes","public-only","gitea-too-old","settings","limit"]"#);
    }

    #[test]
    fn what_is_missing_is_left_out() {
        let s = State { account: None, at: 5, version: "1.2.3".into(), problem: None, catalog: None, used_settings: None, misunderstood: false, pairing: None };
        let id = base64_standard(&[7; 32]);
        assert_eq!(String::from_utf8(s.content(&[7; 32])).unwrap(), format!(r#"{{"at":5,"id":"{id}","misunderstood":false,"version":"1.2.3"}}"#));
    }
}
