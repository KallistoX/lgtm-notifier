//! Keys and names of 32 bytes. None of them can end up in a log by accident: printing one only shows a placeholder.

use base64::{
    Engine,
    engine::general_purpose::{STANDARD, URL_SAFE_NO_PAD},
};
use ed25519_dalek::{Signer, SigningKey};
use hkdf::Hkdf;
use serde::{Deserialize, Deserializer, Serialize, Serializer, de::Error};
use sha2::{Digest, Sha256};

/// Without "=", as usual in addresses.
pub fn base64url(d: impl AsRef<[u8]>) -> String {
    URL_SAFE_NO_PAD.encode(d)
}
pub fn from_base64url(s: &str) -> Option<Vec<u8>> {
    URL_SAFE_NO_PAD.decode(s).ok()
}
/// Inside JSON, the way Swift writes it.
pub fn base64_standard(d: &[u8]) -> String {
    STANDARD.encode(d)
}
pub fn from_base64_standard(s: &str) -> Option<Vec<u8>> {
    STANDARD.decode(s).ok()
}
pub fn sha256(d: &[u8]) -> [u8; 32] {
    Sha256::digest(d).into()
}
/// Another key for each purpose, from the same one.
pub fn derived_key(key: &[u8], info: &str) -> [u8; 32] {
    let mut out = [0; 32];
    Hkdf::<Sha256>::new(None, key).expand(info.as_bytes(), &mut out).expect("32 bytes are not too many");
    out
}
pub fn random<const N: usize>() -> [u8; N] {
    let mut out = [0; N];
    getrandom::fill(&mut out).expect("the system has random numbers");
    out
}

macro_rules! redacted {
    ($name:ident) => {
        impl std::fmt::Debug for $name {
            fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                f.write_str("***")
            }
        }
    };
}
pub(crate) use redacted;

/// The app recognizes a notifier by the public half. Each one makes its key once and keeps it.
#[derive(Clone, PartialEq, Eq)]
pub struct SenderKey([u8; 32]);
redacted!(SenderKey);

impl SenderKey {
    pub fn new() -> Self {
        Self(random())
    }
    pub fn from_bytes(key: [u8; 32]) -> Self {
        Self(key)
    }
    pub fn id(&self) -> [u8; 32] {
        SigningKey::from_bytes(&self.0).verifying_key().to_bytes()
    }
    pub fn sign(&self, content: &[u8]) -> [u8; 64] {
        SigningKey::from_bytes(&self.0).sign(content).to_bytes()
    }
}
impl Default for SenderKey {
    fn default() -> Self {
        Self::new()
    }
}

#[derive(Serialize, Deserialize)]
struct StoredKey {
    key: String,
}
impl Serialize for SenderKey {
    fn serialize<S: Serializer>(&self, s: S) -> Result<S::Ok, S::Error> {
        StoredKey { key: base64_standard(&self.0) }.serialize(s)
    }
}
impl<'de> Deserialize<'de> for SenderKey {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        let stored = StoredKey::deserialize(d)?;
        // Not the reason: it could contain a part of the key.
        let key = from_base64_standard(&stored.key).and_then(|k| k.try_into().ok());
        key.map(Self).ok_or_else(|| D::Error::custom("not a key"))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn hex(s: &str) -> Vec<u8> {
        (0..s.len()).step_by(2).map(|i| u8::from_str_radix(&s[i..i + 2], 16).unwrap()).collect()
    }

    /// Values from the standards, the same as in `CryptoTests.swift`.
    #[test]
    fn standards() {
        assert_eq!(sha256(b"abc")[..], hex("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"));
        // RFC 5869, test case 3, without salt and info. The first 32 of its 42 bytes.
        assert_eq!(derived_key(&[0x0b; 22], "")[..], hex("8da4e775a563c18f715f802a063c5a31b8a11f5c5ee1879ec3454e5f3c738d2d"));
        // RFC 8032, 7.1, test 1.
        let key = SenderKey(hex("9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60").try_into().unwrap());
        assert_eq!(key.id()[..], hex("d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a"));
        let known = "e5564300c360ac729086e2cc806e828a84877f1eb8e5d974d873e065224901555fb8821590a33bacc61e39701cf9b46bd25bf5f0595bbe24655141438e7a100b";
        assert_eq!(key.sign(b"")[..], hex(known));
    }

    #[test]
    fn a_key_survives_and_stays_hidden() {
        let key = SenderKey::new();
        let text = serde_json::to_string(&key).unwrap();
        assert!(serde_json::from_str::<SenderKey>(&text).unwrap() == key);
        assert_eq!(format!("{key:?}"), "***");
        assert!(SenderKey::new() != key);
        for bad in [r#"{"key":"AAAA"}"#, r#"{"key":"?"}"#, "{}"] {
            assert!(!serde_json::from_str::<SenderKey>(bad).unwrap_err().to_string().contains("AAAA"));
        }
    }

    #[test]
    fn base64_for_addresses() {
        assert_eq!(base64url([0xfb, 0xff]), "-_8");
        assert_eq!(from_base64url("-_8"), Some(vec![0xfb, 0xff]));
        for bad in ["+/8", "-_8=", "-_ 8"] {
            assert_eq!(from_base64url(bad), None);
        }
    }
}
