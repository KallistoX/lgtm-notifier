//! App and notifier cannot reach each other directly. So both of them store something at the relay for each address, encrypted, and the relay cannot read it.

use crate::keys::{SenderKey, derived_key, random};
use chacha20poly1305::{ChaCha20Poly1305, KeyInit, aead::Aead};
use ed25519_dalek::{Signature, VerifyingKey};

/// Which of the two. The name is part of the address at the relay and goes into the key.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Slot {
    /// Written by the app.
    Settings,
    /// Written by the notifier.
    State,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SlotError {
    /// Wrong key, cut off, modified or without a valid signature.
    Unreadable,
    /// In a format that is newer than this notifier.
    TooNew,
    /// Does not fit.
    TooLarge,
}

/// The first byte. It goes up when the method or the format changes.
const FORMAT: u8 = 1;
/// The relay does not accept more. Everything has exactly this length, otherwise it would reveal how many repositories someone has.
pub const LENGTH: usize = 16_384;
const NONCE: usize = 12;
const TAG: usize = 16;
const SIGNATURE: usize = 64;
/// What is left for the content.
pub const ROOM: usize = LENGTH - 1 - NONCE - TAG - SIGNATURE;

impl Slot {
    pub fn name(self) -> &'static str {
        match self {
            Self::Settings => "settings",
            Self::State => "state",
        }
    }
    /// A separate one for each direction, otherwise the relay could swap the two.
    fn cipher(self, key: &[u8; 32]) -> ChaCha20Poly1305 {
        ChaCha20Poly1305::new(&derived_key(key, &format!("lgtm/slot/{}/v1", self.name())).into())
    }
    fn signed(self, content: &[u8]) -> Vec<u8> {
        [format!("lgtm/slot/{}/v1\0", self.name()).as_bytes(), content].concat()
    }

    /// `content` is JSON and gets padded with spaces, which JSON does not mind. The signature comes first. Someone who only has the setup code can encrypt,
    /// but not sign.
    pub fn seal(self, mut content: Vec<u8>, slot_key: &[u8; 32], signer: &SenderKey) -> Result<Vec<u8>, SlotError> {
        if content.len() > ROOM {
            return Err(SlotError::TooLarge);
        }
        content.resize(ROOM, b' ');
        let inner = [&signer.sign(&self.signed(&content))[..], &content].concat();
        let nonce: [u8; NONCE] = random();
        let sealed = self.cipher(slot_key).encrypt(&nonce.into(), &inner[..]).map_err(|_| SlotError::TooLarge)?;
        Ok([&[FORMAT][..], &nonce, &sealed].concat())
    }

    /// `signer` gets the content and says whose signature has to be there. It may come from the content itself. Then the signature only proves that it
    /// belongs to it.
    pub fn open(self, sealed: &[u8], slot_key: &[u8; 32], signer: impl FnOnce(&[u8]) -> Option<[u8; 32]>) -> Result<Vec<u8>, SlotError> {
        let (&format, rest) = sealed.split_first().ok_or(SlotError::Unreadable)?;
        if format > FORMAT {
            return Err(SlotError::TooNew);
        }
        let content = || {
            let (nonce, rest) = rest.split_first_chunk::<NONCE>().filter(|_| format == FORMAT)?;
            let inner = self.cipher(slot_key).decrypt(nonce.into(), rest).ok()?;
            let (signature, content) = inner.split_first_chunk::<SIGNATURE>()?;
            let key = VerifyingKey::from_bytes(&signer(content)?).ok()?;
            key.verify_strict(&self.signed(content), &Signature::from_bytes(signature)).ok()?;
            Some(content.to_vec())
        };
        content().ok_or(SlotError::Unreadable)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const KEY: [u8; 32] = [3; 32];

    #[test]
    fn only_untouched_and_with_the_right_keys() {
        let me = SenderKey::new();
        let id = me.id();
        let sealed = Slot::State.seal(b"{}".to_vec(), &KEY, &me).unwrap();
        assert_eq!(sealed.len(), LENGTH);
        let content = Slot::State.open(&sealed, &KEY, |_| Some(id)).unwrap();
        assert!(content.len() == ROOM && content.trim_ascii_end() == b"{}");

        let unreadable = Err(SlotError::Unreadable);
        assert_eq!(Slot::State.open(&sealed, &[4; 32], |_| Some(id)), unreadable);
        assert_eq!(Slot::State.open(&sealed, &KEY, |_| Some(SenderKey::new().id())), unreadable);
        assert_eq!(Slot::State.open(&sealed, &KEY, |_| None), unreadable);
        assert_eq!(Slot::Settings.open(&sealed, &KEY, |_| Some(id)), unreadable);
        for cut in [0, 1, 12, 13, 40, LENGTH - 1] {
            assert_eq!(Slot::State.open(&sealed[..cut], &KEY, |_| Some(id)), unreadable, "{cut}");
        }
        for (at, expected) in [(0, SlotError::TooNew), (1, SlotError::Unreadable), (13, SlotError::Unreadable), (LENGTH - 1, SlotError::Unreadable)] {
            let mut changed = sealed.clone();
            changed[at] ^= 2;
            assert_eq!(Slot::State.open(&changed, &KEY, |_| Some(id)), Err(expected), "{at}");
        }
        let mut old = sealed.clone();
        old[0] = 0;
        assert_eq!(Slot::State.open(&old, &KEY, |_| Some(id)), unreadable);
    }

    /// Both are encrypted with keys from the same setup code. A signature for one must not count for the other.
    #[test]
    fn a_signature_counts_for_one_slot() {
        assert_ne!(Slot::State.signed(b"x"), Slot::Settings.signed(b"x"));
        let me = SenderKey::new();
        assert_ne!(me.sign(&Slot::State.signed(b"x")), me.sign(&Slot::Settings.signed(b"x")));
    }

    #[test]
    fn never_twice_the_same() {
        let me = SenderKey::new();
        assert_ne!(Slot::State.seal(vec![], &KEY, &me), Slot::State.seal(vec![], &KEY, &me));
    }

    #[test]
    fn too_large() {
        let me = SenderKey::new();
        assert!(Slot::State.seal(vec![b' '; ROOM], &KEY, &me).is_ok());
        assert_eq!(Slot::State.seal(vec![b' '; ROOM + 1], &KEY, &me), Err(SlotError::TooLarge));
    }
}
