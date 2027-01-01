//! What both languages have to read the same way. `samples/` was written by the Swift side, `samples/rust/` by this one.
//!
//! Written once and never again: every later version has to read them. If one of these fails, the format needs a new version.

#[path = "common/iphone.rs"]
mod iphone;

use iphone::IPhone;
use lgtm_notifier::{
    date::Date,
    json,
    keys::{SenderKey, base64_standard, base64url, sha256},
    memory::{AppMemory, Entry, Keeper, Memory, NotificationState, Status},
    message::{Checks, Content, Item, Notice},
    pairing::{PairingKey, seal},
    renamed::Meant,
    settings::{Choice, FilterKind, LabelFilter, ReasonChoice, RepoLevel, Settings},
    setup_code::SetupCode,
    slot::{Slot, SlotError},
    state::{Catalog, CatalogEntry, State, Trouble},
};
use serde_json::{Value, json};
use std::{
    collections::{BTreeMap, BTreeSet},
    fs,
    path::{Path, PathBuf},
};

const AT: i64 = 1_798_000_000;
/// The keys of the made-up iPhone in every sample: secret, receiving key, slot key and signing key.
const SECRET: [u8; 32] = [1; 32];
const RECEIVING: [u8; 32] = [2; 32];
const SLOT: [u8; 32] = [3; 32];
const SIGNING: [u8; 32] = [4; 32];
/// The notifier.
const SENDER: [u8; 32] = [5; 32];
/// The key behind the QR code.
const PAIRING: [u8; 32] = [6; 32];

fn folder() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("../samples")
}
fn sample(name: &str) -> Vec<u8> {
    fs::read(folder().join(name)).unwrap_or_else(|e| panic!("{name}: {e}"))
}
fn code() -> SetupCode {
    SetupCode::parse(&String::from_utf8(sample("setup-code-v1.txt")).unwrap()).unwrap()
}

fn iphone() -> IPhone {
    IPhone { secret: SECRET, receiving: RECEIVING, slot: SLOT, signing: SIGNING }
}
fn opened(message: &[u8]) -> Vec<u8> {
    assert_eq!(message.len(), 1549);
    iphone().notification(message).unwrap()
}
fn opened_state(sealed: &[u8]) -> Vec<u8> {
    iphone().state(sealed).unwrap()
}

// MARK: From Swift

#[test]
fn setup_code_from_swift() {
    let c = code();
    assert_eq!((c.relay.as_str(), c.gitea.as_str(), c.slot_key), ("push.test", "git.example", SLOT));
    assert_eq!(c.verify_key, SenderKey::from_bytes(SIGNING).id());
    assert_eq!(c.address.text(), format!("pra_{}", base64url(sha256(&[b"push-relay/v1/address\0", &SECRET[..]].concat()))));
    assert_eq!(c.text().as_bytes(), sample("setup-code-v1.txt").trim_ascii());
    assert_eq!(c.text(), iphone().code("push.test", "git.example"));
}

fn choice() -> Choice {
    Choice {
        reasons: BTreeMap::from([(
            "red".into(),
            ReasonChoice { is_on: true, labels: LabelFilter { kind: FilterKind::Except, labels: BTreeSet::from(["Kind/Bug".into()]), unlabeled: true }, delay: 15 },
        )]),
        repo_levels: BTreeMap::from([("example/infra".into(), RepoLevel::Hidden), ("example/web".into(), RepoLevel::Mine)]),
        even_if_hidden: BTreeSet::from(["example/infra".into()]),
        automatic_labels: BTreeSet::from(["automerge".into()]),
    }
}
fn settings() -> Settings {
    Settings { number: 7, public_key: iphone().public_key(), choice: choice(), accepted: Some(vec![7; 32]), misunderstood: false }
}
#[test]
fn settings_from_swift() {
    let sealed = sample("settings-v1.bin");
    assert_eq!(Settings::open(&sealed, &code()).unwrap(), settings());
    for at in [0, 1, 20, 9000, sealed.len() - 1] {
        let mut changed = sealed.clone();
        changed[at] ^= 0x80;
        assert_eq!(Settings::open(&changed, &code()), Err(if at == 0 { SlotError::TooNew } else { SlotError::Unreadable }), "{at}");
    }
    let mut other = code();
    other.slot_key[0] ^= 1;
    assert_eq!(Settings::open(&sealed, &other), Err(SlotError::Unreadable));
    let mut other = code();
    other.verify_key = SenderKey::from_bytes(SENDER).id();
    assert_eq!(Settings::open(&sealed, &other), Err(SlotError::Unreadable));
    assert_eq!(Settings::open(&sample("state-v1.bin"), &code()), Err(SlotError::Unreadable));
}

/// With everything in it. The same one as in `SenderTests.swift` in the app.
fn state() -> State {
    let reasons = ["comment", "issue", "new", "ready", "red"].map(|k| CatalogEntry { key: k.into(), name: k.into(), on_by_default: k == "ready" });
    let labels = ["Kind/Bug", "Kind/Documentation", "Kind/Enhancement", "Kind/Feature", "Kind/Security", "Priority/High", "Priority/Low"];
    State {
        account: Some("mira".into()),
        at: AT,
        version: "1.0.0".into(),
        problem: Some(Trouble::Gitea),
        catalog: Some(Catalog { reasons: reasons.into(), labels: labels.map(str::to_owned).into() }),
        used_settings: Some(7),
        misunderstood: true,
        pairing: None,
    }
}
/// The notifier never reads one. This shows that it would write the same.
#[test]
fn state_from_swift() {
    let theirs: Value = serde_json::from_slice(&opened_state(&sample("state-v1.bin"))).unwrap();
    let id = json::bytes32(&theirs["id"]).unwrap();
    let mut ours: Value = serde_json::from_slice(&state().content(&id)).unwrap();
    // In the order of the enumeration in Swift.
    let sorted = |v: &mut Value| v["catalog"]["reasons"].as_array_mut().unwrap().sort_by_key(|r| r["key"].to_string());
    let mut theirs = theirs;
    sorted(&mut ours);
    sorted(&mut theirs);
    assert_eq!(theirs, ours);
}

#[test]
fn message_from_swift() {
    assert_eq!(opened(&sample("message-v1.bin")), Content::Notice(Notice::Probe).plaintext(&code().address, AT).unwrap());
}

/// Written by the published notifier 1.0.1 while `tools/end-to-end/run.sh` ran, only the key is replaced.
#[test]
fn memory_from_the_published_notifier() {
    let read = |name: &str| {
        let f = std::env::temp_dir().join(format!("lgtm-{}", base64url(lgtm_notifier::keys::random::<9>())));
        fs::create_dir(&f).unwrap();
        fs::write(f.join("state.json"), sample(&format!("memory/{name}.json"))).unwrap();
        let m = Keeper::read(&f).unwrap();
        fs::remove_dir_all(f).unwrap();
        // Everything in the file is understood, and comes out the same, down to the last digit of the times.
        let original: Value = serde_json::from_slice(&sample(&format!("memory/{name}.json"))).unwrap();
        let ours = serde_json::to_value(&m).unwrap();
        assert!(json::loses_nothing(&original, &ours) && json::loses_nothing(&ours, &original), "{name}");
        assert!(m.app.as_ref().unwrap().key == SenderKey::from_bytes(SENDER));
        m
    };
    let only = |m: &Memory| m.state.pulls["dom/a#1"].statuses.clone();
    let m = read("waiting");
    assert!(m.state.last.is_some() && !m.access_reported && matches!(only(&m)["ready"], Status::Waiting { .. }));
    assert_eq!(only(&read("sent")), BTreeMap::from([("ready".into(), Status::Sent {})]));
    assert!(read("token-reported").access_reported);
    assert!(read("first-start").state.last.is_none());
    assert_eq!(read("everything"), memory());
}

/// The app seals it, the notifier opens it. The relay has to find the same mailbox.
#[test]
fn pairing_from_swift() {
    let key = PairingKey::from_bytes(PAIRING);
    assert!(key.open(&sample("pairing-v1.bin")) == Some(code()));
    assert!(PairingKey::from_bytes(SENDER).open(&sample("pairing-v1.bin")).is_none());
    let relay: Value = serde_json::from_slice(&sample("pairing.json")).unwrap();
    let public = lgtm_notifier::keys::from_base64url(relay["public_key"].as_str().unwrap()).unwrap();
    assert_eq!(relay["credential"], format!("prm_{}", base64url(sha256(&[b"push-relay/v1/pairing\0", &public[..]].concat()))));
}

// MARK: From Rust

fn item() -> Content {
    Content::Item(Item {
        server: "git.example".into(),
        repo: "example/web".into(),
        number: 12,
        reason: "red".into(),
        // Longer than fits, with an emoji of four people right where it ends.
        title: format!("Größer: \"a/b\" {}👨‍👩‍👧‍👦 und mehr", "x".repeat(370)),
        checks: Some(Checks::Failed("build".into())),
        is_new: false,
    })
}
/// Since 1.7.4.
fn new_and_ready() -> Content {
    Content::Item(Item {
        server: "git.example".into(),
        repo: "example/web".into(),
        number: 12,
        reason: "ready".into(),
        title: "fix: a title".into(),
        checks: Some(Checks::None),
        is_new: true,
    })
}
fn memory() -> Memory {
    let entry = |statuses: &[(&str, Status)]| Entry {
        sha: "0123456789abcdef".into(),
        since: Date(819_692_800.123_456_7),
        seen: Date(819_692_860.0),
        labels: vec!["Kind/Bug".into(), "größer".into()],
        statuses: statuses.iter().map(|(k, v)| (k.to_string(), *v)).collect(),
        allowed: BTreeSet::from(["ready".into(), "red".into()]),
        automatic: true,
    };
    Memory {
        state: NotificationState {
            last: Some(Date(819_692_860.987_654_3)),
            pulls: BTreeMap::from([
                ("example/web#12".into(), entry(&[("new", Status::Known {}), ("ready", Status::Waiting { since: Date(819_692_800.000_000_1) }), ("red", Status::Sent {})])),
                ("example/web#13".into(), entry(&[])),
            ]),
            complete: BTreeSet::from(["example/web".into()]),
            unseen: BTreeSet::from(["example/infra".into(), "other".into()]),
        },
        account: Some(7),
        access_reported: true,
        healthy_until: Some(Date(819_694_660.5)),
        app: Some(AppMemory { code: code().fingerprint(), key: SenderKey::from_bytes(SENDER), number: 7, welcomed: true, announced: true }),
        ntfy: None,
        // Not in these files, they are older.
        repos: Meant::default(),
    }
}

fn pairing() -> Value {
    let key = PairingKey::from_bytes(PAIRING);
    json!({"line": key.line(), "mark": key.mark(), "mailbox": key.mailbox()})
}

/// `RustSampleTests.swift` in the app reads the same files. This one makes sure that the notifier still writes what is in there.
#[test]
fn still_written_the_same_way() {
    let sender = SenderKey::from_bytes(SENDER);
    assert_eq!(opened_state(&sample("rust/state-v1.bin")).trim_ascii_end(), state().content(&sender.id()));
    assert_eq!(opened(&sample("rust/message-notice-v1.bin")), Content::Notice(Notice::NewSender).plaintext(&code().address, AT).unwrap());
    assert_eq!(opened(&sample("rust/message-several-v1.bin")), Content::Several(9).plaintext(&code().address, AT).unwrap());
    assert_eq!(opened(&sample("rust/message-item-v1.bin")), item().plaintext(&code().address, AT).unwrap());
    assert_eq!(opened(&sample("rust/message-new-and-ready-v1.bin")), new_and_ready().plaintext(&code().address, AT).unwrap());
    assert_eq!(sample("rust/memory.json"), json::sorted(&memory()));
    assert_eq!(Settings::open(&sample("rust/settings-v1.bin"), &code()).unwrap(), settings());
    let expected = json!({"fingerprint": code().fingerprint(), "collapseID": code().collapse_id("example/web#12 ready"), "sender": base64_standard(&sender.id())});
    assert_eq!(serde_json::from_slice::<Value>(&sample("rust/derived.json")).unwrap(), expected);
    assert!(PairingKey::from_bytes(PAIRING).open(&sample("rust/pairing-v1.bin")) == Some(code()));
    assert_eq!(serde_json::from_slice::<Value>(&sample("rust/pairing.json")).unwrap(), pairing());
}

/// Only for a new format, into the folder in `SAMPLES`: `cargo test --test samples -- --ignored write`
#[test]
#[ignore = "writes files"]
fn write() {
    let to = PathBuf::from(std::env::var("SAMPLES").unwrap());
    let put = |name: &str, d: Vec<u8>| fs::write(to.join(name), d).unwrap();
    let (sender, c) = (SenderKey::from_bytes(SENDER), code());
    put("state-v1.bin", state().seal(&c, &sender).unwrap());
    put("message-notice-v1.bin", Content::Notice(Notice::NewSender).seal(&c.address, AT, &iphone().public_key()).unwrap());
    put("message-several-v1.bin", Content::Several(9).seal(&c.address, AT, &iphone().public_key()).unwrap());
    put("message-item-v1.bin", item().seal(&c.address, AT, &iphone().public_key()).unwrap());
    put("message-new-and-ready-v1.bin", new_and_ready().seal(&c.address, AT, &iphone().public_key()).unwrap());
    put("memory.json", json::sorted(&memory()));
    put("settings-v1.bin", Slot::Settings.seal(json::sorted(&settings()), &SLOT, &SenderKey::from_bytes(SIGNING)).unwrap());
    put("pairing-v1.bin", seal(&c.text(), &PairingKey::from_bytes(PAIRING).line()).unwrap());
    put("pairing.json", json::sorted(&pairing()));
    put("derived.json", json::sorted(&json!({"fingerprint": c.fingerprint(), "collapseID": c.collapse_id("example/web#12 ready"), "sender": base64_standard(&sender.id())})));
}
