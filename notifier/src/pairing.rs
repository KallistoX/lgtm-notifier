//! Getting the setup code from the iPhone with a QR code. In the QR code is a public key, made for this one time. The app seals its setup code for it and
//! leaves that in a mailbox at the relay. `PairingCode.swift` is the other side.

use crate::{
    keys::{base64url, from_base64url, redacted, sha256},
    memory::write_private,
    server::Server,
    setup_code::SetupCode,
};
use hpke::{Deserializable, Kem, OpModeR, OpModeS, Serializable, aead::ChaCha20Poly1305, kdf::HkdfSha256, kem::X25519HkdfSha256, single_shot_open, single_shot_seal};
use serde::{Deserialize, Serialize};
use std::{
    fs, io,
    path::{Path, PathBuf},
};

const PURPOSE: &[u8] = b"lgtm/pairing/v1";
/// The number goes up when the method or the format changes.
const PREFIX: &str = "lgtm-notifier://pair/1/";
/// The key for this one message.
const ENCAPSULATED: usize = 32;

/// Never written anywhere. Without it nobody can open the mailbox later, not even with the QR code.
pub struct PairingKey([u8; 32]);
redacted!(PairingKey);

impl PairingKey {
    pub fn new() -> Self {
        Self(crate::keys::random())
    }
    pub fn from_bytes(key: [u8; 32]) -> Self {
        Self(key)
    }

    /// What the QR code says, and the line below it.
    pub fn line(&self) -> String {
        format!("{PREFIX}{}", base64url(self.public()))
    }
    /// Name and credential of the mailbox in one. It does not give the key away.
    pub fn mailbox(&self) -> String {
        format!("prm_{}", self.derived("push-relay/v1/pairing"))
    }
    /// Goes into the state, so that the app knows that this very QR code worked. Not the name of the mailbox, because that one is a credential.
    pub fn mark(&self) -> String {
        self.derived("lgtm/pairing-mark/v1")
    }
    fn derived(&self, purpose: &str) -> String {
        base64url(sha256(&[purpose.as_bytes(), &[0], &self.public()].concat()))
    }

    /// `None`: not sealed for this key, or no setup code with two addresses that work.
    pub fn open(&self, sealed: &[u8]) -> Option<SetupCode> {
        let (encapsulated, sealed) = sealed.split_at_checked(ENCAPSULATED)?;
        let encapsulated = <X25519HkdfSha256 as Kem>::EncappedKey::from_bytes(encapsulated).ok()?;
        let text = single_shot_open::<ChaCha20Poly1305, HkdfSha256, X25519HkdfSha256>(&OpModeR::Base, &self.private(), &encapsulated, PURPOSE, sealed, b"").ok()?;
        SetupCode::parse(str::from_utf8(&text).ok()?).filter(|c| Server::parse(&c.gitea).is_some() && Server::parse(&c.relay).is_some())
    }

    fn private(&self) -> <X25519HkdfSha256 as Kem>::PrivateKey {
        Deserializable::from_bytes(&self.0).expect("any 32 bytes are a key")
    }
    fn public(&self) -> [u8; 32] {
        X25519HkdfSha256::sk_to_pk(&self.private()).to_bytes().into()
    }
}
impl Default for PairingKey {
    fn default() -> Self {
        Self::new()
    }
}

/// What the app does with the line. Only for tests.
pub fn seal(text: &str, line: &str) -> Option<Vec<u8>> {
    let key = <X25519HkdfSha256 as Kem>::PublicKey::from_bytes(&from_base64url(line.strip_prefix(PREFIX)?)?).ok()?;
    let (encapsulated, sealed) = single_shot_seal::<ChaCha20Poly1305, HkdfSha256, X25519HkdfSha256>(&OpModeS::Base, &key, PURPOSE, text.as_bytes(), b"").ok()?;
    Some([&encapsulated.to_bytes()[..], &sealed].concat())
}

/// The setup code that arrived this way. `secrets/setup-code` comes first.
#[derive(Clone, PartialEq, Eq)]
pub struct Paired {
    pub code: SetupCode,
    /// `PairingKey::mark`
    pub mark: String,
    /// In seconds since 1970.
    pub at: i64,
}
redacted!(Paired);

#[derive(Serialize, Deserialize)]
struct Raw {
    code: String,
    mark: String,
    at: i64,
}

impl Paired {
    fn file(state: &Path) -> PathBuf {
        state.join("setup-code")
    }
    pub fn read(state: &Path) -> Option<Self> {
        let raw: Raw = serde_json::from_slice(&fs::read(Self::file(state)).ok()?).ok()?;
        Some(Self { code: SetupCode::parse(&raw.code)?, mark: raw.mark, at: raw.at })
    }
    /// The running notifier finds it at its next look.
    pub fn write(&self, state: &Path) -> io::Result<()> {
        write_private(&Self::file(state), &crate::json::sorted(&Raw { code: self.code.text(), mark: self.mark.clone(), at: self.at }))
    }
}
