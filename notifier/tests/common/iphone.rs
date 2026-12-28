//! The iPhone, as far as the notifier has to do with it: `PushKeys.swift`, `SlotSeal.swift` and `PairingCode.swift` in the app.
//!
//! It opens and seals everything itself, with the same packages but without the code of the notifier. Otherwise a mistake in there would cancel itself out.
//! `samples.rs` lets it open what the app has written, so it cannot be wrong in the same way either.
#![allow(dead_code, reason = "every test uses another part of it")]

use base64::{
    Engine,
    engine::general_purpose::{STANDARD, URL_SAFE_NO_PAD},
};
use chacha20poly1305::{KeyInit, aead::Aead};
use ed25519_dalek::{Signature, Signer, SigningKey, VerifyingKey};
use hkdf::Hkdf;
use hpke::{Deserializable, Kem, OpModeR, OpModeS, Serializable, aead::ChaCha20Poly1305, kdf::HkdfSha256, kem::X25519HkdfSha256, single_shot_open, single_shot_seal};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};

type Key = [u8; 32];

const FORMAT: u8 = 1;
/// Of what is stored at the relay, and what is left of it for the content: without format, nonce, tag and signature.
const SLOT: usize = 16_384;
const ROOM: usize = SLOT - 1 - 12 - 16 - 64;
/// In seconds. Someone on the way could send an old notification once more.
const LIFETIME: i64 = 86_400;

fn random() -> Key {
    let mut key = [0; 32];
    getrandom::fill(&mut key).unwrap();
    key
}
fn base64url(d: impl AsRef<[u8]>) -> String {
    URL_SAFE_NO_PAD.encode(d)
}
fn hash(purpose: &str, d: &Key) -> String {
    base64url(Sha256::digest([purpose.as_bytes(), &[0], d].concat()))
}
fn opened(sealed: &[u8], key: &Key, purpose: &str) -> Option<Vec<u8>> {
    let (encapsulated, sealed) = sealed.split_at_checked(32)?;
    let (key, encapsulated) = (Deserializable::from_bytes(key).ok()?, Deserializable::from_bytes(encapsulated).ok()?);
    single_shot_open::<ChaCha20Poly1305, HkdfSha256, X25519HkdfSha256>(&OpModeR::Base, &key, &encapsulated, purpose.as_bytes(), sealed, b"").ok()
}

pub struct IPhone {
    /// Proves to the relay who it is.
    pub secret: Key,
    /// For notifications.
    pub receiving: Key,
    /// For what is stored at the relay.
    pub slot: Key,
    /// For the settings.
    pub signing: Key,
}
impl IPhone {
    pub fn new() -> Self {
        Self { secret: random(), receiving: random(), slot: random(), signing: random() }
    }
    pub fn address(&self) -> String {
        format!("pra_{}", hash("push-relay/v1/address", &self.secret))
    }
    pub fn public_key(&self) -> Key {
        X25519HkdfSha256::sk_to_pk(&Deserializable::from_bytes(&self.receiving).unwrap()).to_bytes().into()
    }
    /// The setup code.
    pub fn code(&self, relay: &str, gitea: &str) -> String {
        let verify = SigningKey::from_bytes(&self.signing).verifying_key();
        let content = json!({"relay": relay, "gitea": gitea, "address": self.address(), "slotKey": base64url(self.slot), "verifyKey": base64url(verify.as_bytes())});
        format!("lgtm-notifier://1/{}", base64url(content.to_string()))
    }

    fn cipher(&self, slot: &str) -> chacha20poly1305::ChaCha20Poly1305 {
        let mut key = [0; 32];
        Hkdf::<Sha256>::new(None, &self.slot).expand(format!("lgtm/slot/{slot}/v1").as_bytes(), &mut key).unwrap();
        chacha20poly1305::ChaCha20Poly1305::new(&key.into())
    }
    fn signed(slot: &str, content: &[u8]) -> Vec<u8> {
        [format!("lgtm/slot/{slot}/v1\0").as_bytes(), content].concat()
    }
    /// Sealed and signed, for the relay. `choice` as in `SenderChoice`.
    pub fn settings(&self, number: i64, choice: &Value) -> Vec<u8> {
        let mut content = json!({"number": number, "publicKey": STANDARD.encode(self.public_key()), "choice": choice}).to_string().into_bytes();
        assert!(content.len() <= ROOM);
        content.resize(ROOM, b' ');
        let signature = SigningKey::from_bytes(&self.signing).sign(&Self::signed("settings", &content)).to_bytes();
        let nonce: [u8; 12] = random()[..12].try_into().unwrap();
        let sealed = self.cipher("settings").encrypt(&nonce.into(), &[&signature[..], &content].concat()[..]).unwrap();
        [&[FORMAT][..], &nonce, &sealed].concat()
    }
    /// What the notifier says about itself. The signature has to belong to the key in there.
    pub fn state(&self, sealed: &[u8]) -> Option<Vec<u8>> {
        let (nonce, sealed) = sealed.strip_prefix(&[FORMAT])?.split_first_chunk::<12>()?;
        let inner = self.cipher("state").decrypt(nonce.into(), sealed).ok()?;
        let (signature, content) = inner.split_first_chunk::<64>()?;
        let id = STANDARD.decode(serde_json::from_slice::<Value>(content).ok()?["id"].as_str()?).ok()?;
        let id = VerifyingKey::from_bytes(&id.try_into().ok()?).ok()?;
        id.verify_strict(&Self::signed("state", content), &Signature::from_bytes(signature)).ok()?;
        Some(content.to_vec())
    }

    /// The content of a notification, whatever it says.
    pub fn notification(&self, sealed: &[u8]) -> Option<Vec<u8>> {
        opened(sealed.strip_prefix(&[FORMAT])?, &self.receiving, "lgtm/notification/v1")
    }
    /// What someone gets to see of `payload`, in short. `None`: The app would not show it, because it is not for this iPhone, too old or incomplete.
    pub fn shown(&self, payload: &str, now: i64) -> Option<String> {
        let v: Value = serde_json::from_slice(&self.notification(&URL_SAFE_NO_PAD.decode(payload).ok()?)?).ok()?;
        if v["to"] != self.address() || now - v["at"].as_i64()? > LIFETIME {
            return None;
        }
        match (v["notice"].as_str(), v["count"].as_i64()) {
            (Some("several"), Some(n)) if n > 0 => return Some(format!("several {n}")),
            (Some(notice), _) => return Some(notice.to_owned()),
            _ => {}
        }
        let target = &v["target"];
        let (repo, number) = (target["repo"].as_str()?, target["number"].as_i64().filter(|n| *n > 0)?);
        let is_name = |s: &str| !["", ".", ".."].contains(&s) && s.chars().all(|c| c.is_ascii_alphanumeric() || "._-".contains(c));
        let is_whole = repo.split_once('/').is_some_and(|(owner, name)| is_name(owner) && is_name(name)) && !target["server"].as_str()?.is_empty() && target["kind"] == "pull";
        is_whole.then_some(format!("{} {repo}#{number} {}", v["reason"].as_str()?, v["title"].as_str().unwrap_or_default()))
    }
}

/// The QR code of a notifier, after scanning it.
pub struct Scanned(Key);
impl Scanned {
    pub fn read(line: &str) -> Option<Self> {
        Some(Self(URL_SAFE_NO_PAD.decode(line.strip_prefix("lgtm-notifier://pair/1/")?).ok()?.try_into().ok()?))
    }
    pub fn public_key(&self) -> String {
        base64url(self.0)
    }
    /// Where the setup code goes at the relay. Name and credential in one.
    pub fn mailbox(&self) -> String {
        format!("prm_{}", hash("push-relay/v1/pairing", &self.0))
    }
    /// Is in the state of the notifier that has shown this QR code.
    pub fn mark(&self) -> String {
        hash("lgtm/pairing-mark/v1", &self.0)
    }
    pub fn sealed(&self, code: &str) -> Vec<u8> {
        let key = <X25519HkdfSha256 as Kem>::PublicKey::from_bytes(&self.0).unwrap();
        let (encapsulated, sealed) = single_shot_seal::<ChaCha20Poly1305, HkdfSha256, X25519HkdfSha256>(&OpModeS::Base, &key, b"lgtm/pairing/v1", code.as_bytes(), b"").unwrap();
        [&encapsulated.to_bytes()[..], &sealed].concat()
    }
}
