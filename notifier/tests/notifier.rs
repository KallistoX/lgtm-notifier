//! The whole notifier. Everything around it is made up: the files, an iPhone, the relay and Gitea. Only the clock is set by hand.

#[path = "common/gitea.rs"]
mod fake;
#[path = "common/net.rs"]
mod net;

use fake::{Clock, check, pull, pulls, repo};
use hpke::{Deserializable, Kem, OpModeR, Serializable, aead::ChaCha20Poly1305, kdf::HkdfSha256, kem::X25519HkdfSha256, single_shot_open};
use lgtm_notifier::{
    authorities::Authorities,
    config::Config,
    date::Date,
    gitea::AccessError,
    json,
    keys::{SenderKey, base64url, from_base64url, random},
    memory::Keeper,
    notifier::Notifier,
    pairing::Paired,
    problem::Problem,
    secret_files::SecretFile,
    settings::{Choice, LabelFilter, ReasonChoice, RepoLevel, Settings},
    setup_code::{DeliveryAddress, SetupCode},
    slot::Slot,
};
use net::{Reply, Request, Server, answering, authority, certificate, reply, trusting};
use serde_json::{Value, json};
use std::{
    collections::BTreeSet,
    fs,
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
    rc::Rc,
    sync::{Arc, LazyLock, Mutex, MutexGuard},
    time::Duration,
};

type PrivateKey = <X25519HkdfSha256 as Kem>::PrivateKey;

/// What the app keeps to itself.
struct Phone {
    address: DeliveryAddress,
    slot_key: [u8; 32],
    signer: SenderKey,
    receiving: PrivateKey,
    number: i64,
}
impl Phone {
    fn new() -> Self {
        let address = DeliveryAddress::parse(&format!("pra_{}", base64url(random::<32>()))).unwrap();
        let receiving = PrivateKey::from_bytes(&random::<32>()).unwrap();
        Self { address, slot_key: random(), signer: SenderKey::new(), receiving, number: 0 }
    }
    fn settings(&self, choice: Choice, accepted: Option<Vec<u8>>, number: i64) -> Vec<u8> {
        let public_key = X25519HkdfSha256::sk_to_pk(&self.receiving).to_bytes().into();
        let s = Settings { number, public_key, choice, accepted, misunderstood: false };
        Slot::Settings.seal(json::sorted(&s), &self.slot_key, &self.signer).unwrap()
    }
    fn state(&self, sealed: &[u8]) -> Option<Value> {
        let id = |c: &[u8]| json::bytes32(&serde_json::from_slice::<Value>(c).ok()?["id"]);
        serde_json::from_slice(&Slot::State.open(sealed, &self.slot_key, id).ok()?).ok()
    }
    fn message(&self, sealed: &[u8]) -> Option<Value> {
        let key = <X25519HkdfSha256 as Kem>::EncappedKey::from_bytes(sealed.get(1..33)?).ok()?;
        let info = b"lgtm/notification/v1";
        let text = single_shot_open::<ChaCha20Poly1305, HkdfSha256, X25519HkdfSha256>(&OpModeR::Base, &self.receiving, &key, info, &sealed[33..], b"").ok()?;
        let end = text.iter().rposition(|b| *b == b'}')?;
        serde_json::from_slice(&text[..=end]).ok()
    }
}

struct Refusal {
    /// How the path ends. Empty: every request.
    path: &'static str,
    status: u16,
    word: &'static str,
    wait: Option<i64>,
}
struct Relay {
    phone: Phone,
    refusal: Option<Refusal>,
    settings: Option<Vec<u8>>,
    tag: u32,
    messages: Vec<Value>,
    collapse: Vec<String>,
    states: Vec<Value>,
}
impl Relay {
    fn answer(&mut self, r: &Request) -> Reply {
        let error = |status, word: &str| reply(status, json!({"error": word}).to_string());
        if r.header("Authorization") != Some(&format!("Bearer {}", self.phone.address.text())) {
            return error(400, "bad_credentials");
        }
        if let Some(f) = self.refusal.as_ref().filter(|f| r.path.ends_with(f.path)) {
            let a = error(f.status, f.word);
            return f.wait.map_or(a.clone(), |w| a.with("Retry-After", w));
        }
        match (r.method.as_str(), r.path.as_str()) {
            ("GET", "/v1/slots/settings") => {
                let tag = format!("\"{}\"", self.tag);
                match &self.settings {
                    None => reply(204, ""),
                    Some(_) if r.header("If-None-Match") == Some(&tag) => reply(304, ""),
                    Some(s) => reply(200, s.clone()).with("ETag", tag),
                }
            }
            ("PUT", "/v1/slots/state") => match self.phone.state(&r.body).filter(|_| r.body.len() == 16_384) {
                Some(s) => {
                    self.states.push(s);
                    reply(204, "")
                }
                None => error(400, "bad_request"),
            },
            ("POST", "/v1/notification") => {
                let v: Value = serde_json::from_slice(&r.body).unwrap();
                let (id, payload) = (v["collapse_id"].as_str().unwrap(), from_base64url(v["payload"].as_str().unwrap()).unwrap());
                let Some(m) = self.phone.message(&payload).filter(|_| v["ttl"] == 86_400 && !id.is_empty() && id.len() <= 64) else { return error(400, "bad_request") };
                self.messages.push(m);
                self.collapse.push(id.into());
                reply(201, "{}")
            }
            _ => reply(404, ""),
        }
    }
}

/// One certificate for all of them.
static AUTHORITY: LazyLock<(net::Certificate, net::Certificate)> = LazyLock::new(|| {
    let ca = authority();
    let own = certificate("localhost", true, Some(false), net::VALID, Some(&ca));
    (ca, own)
});

struct Rig {
    folder: PathBuf,
    now: Date,
    gitea: Arc<Mutex<fake::Gitea>>,
    relay: Arc<Mutex<Relay>>,
    gitea_server: Server,
    relay_server: Server,
    log: Arc<Mutex<Vec<String>>>,
}
impl Drop for Rig {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.folder);
    }
}
impl Rig {
    fn new() -> Self {
        let folder = std::env::temp_dir().join(format!("lgtm-{}", base64url(random::<9>())));
        for f in ["secrets", "state"] {
            fs::create_dir_all(folder.join(f)).unwrap();
        }
        let gitea = Arc::new(Mutex::new(fake::Gitea::new([("a/b", repo(vec![]))])));
        let relay = Relay { phone: Phone::new(), refusal: None, settings: None, tag: 0, messages: vec![], collapse: vec![], states: vec![] };
        let relay = Arc::new(Mutex::new(relay));
        let (g, r) = (gitea.clone(), relay.clone());
        let gitea_server = answering(Some(&AUTHORITY.1), move |q| g.lock().unwrap().answer(q));
        let relay_server = answering(Some(&AUTHORITY.1), move |q| r.lock().unwrap().answer(q));
        let rig = Self { folder, now: Date::read("2026-12-23T04:26:40Z").unwrap(), gitea, relay, gitea_server, relay_server, log: Arc::default() };
        rig.write("gitea-token", "good\n");
        rig.write("setup-code", &(rig.code() + "\n"));
        rig.choose(|_| {});
        rig
    }
    fn gitea(&self) -> MutexGuard<'_, fake::Gitea> {
        self.gitea.lock().unwrap()
    }
    fn relay(&self) -> MutexGuard<'_, Relay> {
        self.relay.lock().unwrap()
    }
    fn set_pulls(&self, pulls: Vec<Value>) {
        self.gitea().repo("a/b").pulls = pulls;
    }

    fn code(&self) -> String {
        let r = self.relay();
        let server = |s: &Server| format!("localhost:{}", s.port);
        let (address, slot_key, verify_key) = (r.phone.address.clone(), r.phone.slot_key, r.phone.signer.id());
        SetupCode { relay: server(&self.relay_server), gitea: server(&self.gitea_server), address, slot_key, verify_key }.text()
    }
    fn write(&self, name: &str, text: &str) {
        fs::write(self.folder.join("secrets").join(name), text).unwrap();
    }

    /// What the app does when someone changes something.
    fn choose(&self, f: impl FnOnce(&mut Choice)) {
        self.choose_with(None, f);
    }
    fn choose_with(&self, accepted: Option<Vec<u8>>, f: impl FnOnce(&mut Choice)) {
        let mut c = Choice::default();
        f(&mut c);
        let mut r = self.relay();
        r.phone.number += 1;
        let sealed = r.phone.settings(c, accepted, r.phone.number);
        r.settings = Some(sealed);
        r.tag += 1;
    }
    fn store_settings(&self, sealed: Option<Vec<u8>>) {
        let mut r = self.relay();
        r.settings = sealed;
        r.tag += 1;
    }
    fn refuse(&self, path: &'static str, status: u16, word: &'static str, wait: Option<i64>) {
        self.relay().refusal = Some(Refusal { path, status, word, wait });
    }
    fn accept(&self) {
        self.relay().refusal = None;
    }

    fn config(&self) -> Config {
        Config {
            interval: 60,
            internal_address: None,
            ca_file: None,
            relay: lgtm_notifier::server::Server::parse("relay.test").unwrap(),
            secrets: self.folder.join("secrets"),
            state: self.folder.join("state"),
            ntfy: lgtm_notifier::config::NtfyOptions::default(),
        }
    }
    fn notifier(&self) -> Notifier {
        let log = self.log.clone();
        let log = Rc::new(move |t: &str| log.lock().unwrap().push(t.to_owned()));
        Notifier::new(self.config(), trusting(&AUTHORITY.0), |_| None, log, "1.2.3", Duration::ZERO)
    }
    /// Goes on by a minute each time.
    fn rounds(&mut self, n: &mut Notifier, count: usize) {
        for _ in 0..count {
            self.now = self.now + 60.0;
            n.round(self.now);
        }
    }

    /// What arrived since the last call.
    fn arrived(&self) -> Vec<String> {
        let text = |v: &Value| v.as_str().unwrap().to_owned();
        std::mem::take(&mut self.relay().messages)
            .iter()
            .map(|m| match (m.get("notice"), m.get("count")) {
                (Some(kind), Some(n)) => format!("{} {n}", text(kind)),
                (Some(kind), None) => text(kind),
                _ => format!("{}{} {}#{}", if m.get("isNew").is_some() { "new and " } else { "" }, text(&m["reason"]), text(&m["target"]["repo"]), m["target"]["number"]),
            })
            .collect()
    }
    fn states(&self) -> usize {
        self.relay().states.len()
    }
    /// From the last state.
    fn told(&self, field: &str) -> Value {
        self.relay().states.last().unwrap()[field].clone()
    }
    fn senders(&self) -> Vec<Value> {
        self.relay().states.iter().map(|s| s["id"].clone()).collect()
    }
    fn is_healthy(&self) -> bool {
        Keeper::read(&self.config().state).and_then(|m| m.healthy_until).is_some_and(|t| t > self.now)
    }
    fn said(&self) -> String {
        self.log.lock().unwrap().join("\n")
    }
    fn notifications(&self) -> usize {
        self.relay_server.count("/v1/notification")
    }
}
fn nothing() -> [&'static str; 0] {
    []
}

// MARK: What arrives

#[test]
fn from_the_first_start_to_a_notification() {
    let mut r = Rig::new();
    let mut n = r.notifier();
    r.set_pulls(pulls(1..=1));
    r.rounds(&mut n, 1);
    // Whatever is there already is no news.
    assert_eq!(r.arrived(), ["set-up"]);
    r.set_pulls(pulls(1..=2));
    r.rounds(&mut n, 1);
    // The checks may not even have started yet.
    assert_eq!(r.arrived(), nothing());
    r.rounds(&mut n, 1);
    assert_eq!(r.arrived(), ["ready a/b#2"]);
    r.rounds(&mut n, 3);
    assert_eq!(r.arrived(), nothing());
    assert!(r.is_healthy());
}

#[test]
fn looks_again_soon_after_a_new_commit() {
    let mut r = Rig::new();
    let mut n = r.notifier();
    r.rounds(&mut n, 1);
    r.set_pulls(pulls(1..=1));
    r.now = r.now + 60.0;
    assert_eq!(n.round(r.now), r.now + 20.0);
    r.now = r.now + 20.0;
    r.arrived();
    assert_eq!(n.round(r.now), r.now + 60.0);
    assert_eq!(r.arrived(), ["ready a/b#1"]);
}

#[test]
fn nothing_twice_after_a_restart() {
    let mut r = Rig::new();
    let mut first = r.notifier();
    r.rounds(&mut first, 1);
    r.set_pulls(pulls(1..=1));
    let mut second = r.notifier();
    r.rounds(&mut second, 2);
    assert_eq!(r.arrived(), ["set-up", "ready a/b#1"]);
    let mut third = r.notifier();
    r.rounds(&mut third, 3);
    assert_eq!(r.arrived(), nothing());
    // It is still the same one for the app.
    let all = r.senders();
    assert!(all.len() == 3 && all.iter().all(|s| *s == all[0]));
}

/// Without checks it is ready at once. That is one notification, and not two within seconds.
#[test]
fn new_and_ready_at_once_is_one_notification() {
    for (checks, expected) in [(json!([]), vec!["new and ready a/b#1"]), (check("pending"), vec!["new a/b#1", "ready a/b#1"])] {
        let mut r = Rig::new();
        r.choose(|c| drop(c.reasons.insert("new".into(), switched(true))));
        r.gitea().repo("a/b").checks = checks;
        r.gitea().repo("a/b").broken = vec![("branch_protections", reply(200, "[]"))];
        let mut n = r.notifier();
        r.rounds(&mut n, 1);
        r.arrived();
        r.set_pulls(pulls(1..=1));
        r.now = r.now + 60.0;
        assert_eq!(n.round(r.now), r.now + 20.0);
        assert_eq!(r.arrived(), nothing());
        r.now = r.now + 20.0;
        n.round(r.now);
        assert_eq!(r.arrived(), expected[..1]);
        r.gitea().repo("a/b").checks = check("success");
        r.rounds(&mut n, 3);
        assert_eq!(r.arrived(), expected[1..]);
    }
}

fn switched(is_on: bool) -> ReasonChoice {
    ReasonChoice { is_on, labels: LabelFilter::default(), delay: 0 }
}
#[test]
fn follows_the_choice_in_the_app() {
    let mut r = Rig::new();
    let mut n = r.notifier();
    r.rounds(&mut n, 1);
    r.choose(|c| c.reasons.extend([("ready".into(), switched(false)), ("red".into(), switched(true))]));
    r.set_pulls(pulls(1..=1));
    r.rounds(&mut n, 3);
    assert_eq!(r.arrived(), ["set-up"]);
    r.gitea().repo("a/b").checks = check("failure");
    r.rounds(&mut n, 1);
    assert_eq!(r.arrived(), ["red a/b#1"]);
    assert_eq!(r.told("settings"), 2);
}

// MARK: Someone renames a repository

/// With it, the notifier only asks for what changed.
const NIGHT: Option<&str> = Some("Wed, 23 Dec 2026 04:26:40 GMT");
/// Opened right now, so its age does not give away that it is not news.
fn fresh(n: i64, now: Date) -> Value {
    let mut p = pull(n);
    p["created_at"] = json!(now.text());
    p
}
fn hide(r: &Rig, names: &[&str], even_if_hidden: &[&str]) {
    r.choose(|c| {
        c.reasons.insert("new".into(), switched(true));
        c.repo_levels = names.iter().map(|n| ((*n).into(), RepoLevel::Hidden)).collect();
        c.even_if_hidden = even_if_hidden.iter().map(|n| (*n).into()).collect();
    });
}

#[test]
fn stays_hidden_under_a_new_name() {
    for (is_own, concerns) in [(true, false), (true, true), (false, true)] {
        // How old the list of repositories is at that moment, up to the ten minutes for which it is kept.
        for wait in [1, 5, 9, 10] {
            for restarts in [false, true] {
                let mut r = Rig::new();
                hide(&r, &["x/quiet"], &[]);
                r.gitea().add("x/quiet", fake::Repo { is_own, concerns, ..repo(pulls(1..=1)) });
                r.gitea().add("x/other", repo(pulls(1..=1)));
                let mut n = r.notifier();
                r.rounds(&mut n, wait);
                assert_eq!(r.arrived(), ["set-up"]);
                r.gitea().rename("x/quiet", "x/loud");
                if restarts {
                    n = r.notifier();
                }
                for i in 2..=4 {
                    let p = fresh(i, r.now);
                    r.gitea().repo("x/loud").pulls.push(p);
                    r.rounds(&mut n, 7);
                }
                assert_eq!(r.arrived(), nothing(), "own: {is_own}, concerns: {concerns}, after {wait}, restarts: {restarts}");
                // The others still arrive.
                let p = fresh(2, r.now);
                r.gitea().repo("x/other").pulls.push(p);
                r.rounds(&mut n, 2);
                assert_eq!(r.arrived(), ["new and ready x/other#2"]);
            }
        }
    }
}

#[test]
fn an_exception_moves_along() {
    let mut r = Rig::new();
    hide(&r, &["a/b"], &["a/b"]);
    r.set_pulls(pulls(1..=1));
    let mut n = r.notifier();
    r.rounds(&mut n, 1);
    r.arrived();
    r.gitea().rename("a/b", "a/c");
    r.rounds(&mut n, 11);
    // What was there before is no news.
    assert_eq!(r.arrived(), nothing());
    let p = fresh(2, r.now);
    r.gitea().repo("a/c").pulls.push(p);
    r.rounds(&mut n, 2);
    assert_eq!(r.arrived(), ["new and ready a/c#2"]);
}

/// The old name is free then, and nobody has hidden what comes there.
#[test]
fn another_one_with_the_old_name() {
    let mut r = Rig::new();
    hide(&r, &["a/b"], &[]);
    let mut n = r.notifier();
    r.rounds(&mut n, 1);
    r.gitea().rename("a/b", "a/c");
    r.gitea().add("a/b", repo(vec![]));
    r.rounds(&mut n, 11);
    r.arrived();
    for name in ["a/b", "a/c"] {
        let p = fresh(1, r.now);
        r.gitea().repo(name).pulls.push(p);
    }
    r.rounds(&mut n, 2);
    assert_eq!(r.arrived(), ["new and ready a/b#1"]);
}

/// Later the app notices, and its settings have the names from now. That must not swap it back. Or it was faster than the notifier.
#[test]
fn two_swapped_their_names() {
    for notifier_is_first in [true, false] {
        let mut r = Rig::new();
        r.gitea().time = NIGHT;
        r.gitea().add("a/c", repo(vec![]));
        let hides = |r: &Rig, hidden: &str, shown: &str| {
            r.choose(|c| {
                c.reasons.insert("new".into(), switched(true));
                c.repo_levels = [(hidden.into(), RepoLevel::Hidden), (shown.into(), RepoLevel::All)].into();
            });
        };
        hides(&r, "a/b", "a/c");
        let mut n = r.notifier();
        r.rounds(&mut n, 2);
        r.arrived();
        for (old, new) in [("a/b", "x/x"), ("a/c", "a/b"), ("x/x", "a/c")] {
            r.gitea().rename(old, new);
        }
        for (i, app_knows) in [(1, !notifier_is_first), (2, true)] {
            if app_knows {
                hides(&r, "a/c", "a/b");
            }
            r.rounds(&mut n, 11);
            assert_eq!(r.arrived(), nothing());
            for name in ["a/b", "a/c"] {
                let p = fresh(i, r.now);
                let mut g = r.gitea();
                let repo = g.repo(name);
                repo.pulls.push(p.clone());
                repo.changed = vec![p];
            }
            r.rounds(&mut n, 2);
            assert_eq!(r.arrived(), [format!("new and ready a/b#{i}")], "notifier first: {notifier_is_first}, app knows: {app_knows}");
        }
    }
}

/// Also without a choice for it. What was there before is no news under the new name, whenever the notifier hears of it.
#[test]
fn a_new_name_is_no_news() {
    for wait in 1..=12 {
        let mut r = Rig::new();
        r.gitea().time = NIGHT;
        r.choose(|c| drop(c.reasons.insert("new".into(), switched(true))));
        r.set_pulls(pulls(1..=2));
        let mut n = r.notifier();
        r.rounds(&mut n, wait);
        r.arrived();
        r.gitea().rename("a/b", "a/c");
        r.rounds(&mut n, 40);
        assert_eq!(r.arrived(), nothing(), "after {wait}");
    }
}

/// It loads everything again when it notices. After that it asks for as little as before.
#[test]
fn a_new_name_costs_requests_only_once() {
    let mut r = Rig::new();
    hide(&r, &["x/quiet"], &[]);
    r.gitea().time = NIGHT;
    r.gitea().add("x/quiet", fake::Repo { concerns: true, ..repo(pulls(1..=1)) });
    let mut n = r.notifier();
    let mut requests = |r: &mut Rig, rounds| {
        r.rounds(&mut n, rounds);
        std::mem::take(&mut *r.gitea_server.seen.lock().unwrap()).len()
    };
    requests(&mut r, 3);
    let usual = requests(&mut r, 1);
    r.gitea().rename("x/quiet", "x/loud");
    assert!(requests(&mut r, 1) > usual);
    requests(&mut r, 2);
    assert_eq!(requests(&mut r, 1), usual);
}

/// Looks at Gitea every minute, and somewhere between two looks someone opens a pull request. After how many looks does it arrive?
fn looks_until_a_new_one_arrives(ahead: f64, late: f64, seconds: f64) -> Option<usize> {
    let mut r = Rig::new();
    r.choose(|c| c.reasons.extend([("new".into(), switched(true)), ("ready".into(), switched(false))]));
    let mut n = r.notifier();
    let mut look = |r: &mut Rig| {
        let now = r.now + 60.0;
        r.gitea().clock = Some(Clock { now, ahead, late });
        r.rounds(&mut n, 1);
        r.arrived()
    };
    (0..3).for_each(|_| drop(look(&mut r)));
    let mut p = pull(1);
    p["created_at"] = json!((r.now + seconds).text());
    p["updated_at"] = p["created_at"].clone();
    r.set_pulls(vec![p]);
    (1..=20).find(|_| look(&mut r).contains(&"new a/b#1".to_owned()))
}
/// A proxy puts its own time into the answers of Gitea, and that clock may be wrong.
#[test]
fn finds_a_new_one_although_a_clock_is_ahead() {
    for ahead in [0.0, 60.0, 600.0] {
        for seconds in [1.0, 20.0, 40.0, 59.0] {
            assert_eq!(looks_until_a_new_one_arrives(ahead, 0.0, seconds), Some(1), "{ahead} s ahead, after {seconds} s");
        }
    }
}
/// Gitea adds a pull request to its search only afterwards, and that can take a while on a busy server.
#[test]
fn finds_a_new_one_although_the_search_is_late() {
    for late in [60.0, 300.0] {
        for seconds in [1.0, 20.0, 40.0, 59.0] {
            let looks = looks_until_a_new_one_arrives(0.0, late, seconds).unwrap_or(99);
            assert!(looks as f64 <= late / 60.0 + 1.0, "{late} s late, after {seconds} s: {looks}");
        }
    }
}
/// Someone corrected the clock, for example after a restart. What the search asks for must not stay in the future.
#[test]
fn finds_a_new_one_after_a_clock_was_set_back() {
    let mut r = Rig::new();
    r.choose(|c| c.reasons.extend([("new".into(), switched(true)), ("ready".into(), switched(false))]));
    let mut n = r.notifier();
    let mut look = |r: &mut Rig, ahead| {
        r.gitea().clock = Some(Clock { now: r.now + 60.0, ahead, late: 0.0 });
        r.rounds(&mut n, 1);
        r.arrived()
    };
    (0..3).for_each(|_| drop(look(&mut r, 3600.0)));
    let mut p = pull(1);
    p["updated_at"] = json!((r.now + 20.0).text());
    p["created_at"] = p["updated_at"].clone();
    r.set_pulls(vec![p]);
    let found = (1..=20).find(|_| look(&mut r, 0.0).contains(&"new a/b#1".to_owned()));
    assert!(found.is_some_and(|n| n <= 2), "{found:?}");
}

/// The relay sees that value. It must stay the same for a pull request and tell nothing about it.
#[test]
fn a_newer_one_replaces_the_older_one() {
    let mut r = Rig::new();
    let mut n = r.notifier();
    r.rounds(&mut n, 1);
    r.set_pulls(pulls(1..=2));
    r.rounds(&mut n, 2);
    let mut changed = pull(1);
    changed["head"]["sha"] = json!("s9");
    r.set_pulls(vec![changed, pull(2)]);
    r.rounds(&mut n, 2);
    assert_eq!(r.arrived(), ["set-up", "ready a/b#1", "ready a/b#2", "ready a/b#1"]);
    let c = r.relay().collapse.clone();
    assert!(c.len() == 4 && c[1] == c[3] && BTreeSet::from_iter(&c).len() == 3);
    assert!(!c.concat().contains("a/b"));
}

// MARK: The relay

#[test]
fn keeps_what_the_relay_did_not_take() {
    let mut r = Rig::new();
    let mut n = r.notifier();
    r.rounds(&mut n, 1);
    r.refuse("/v1/notification", 503, "apns_unavailable", Some(5));
    r.set_pulls(pulls(1..=2));
    r.rounds(&mut n, 3);
    // After the first refusal it does not try the others.
    assert_eq!(r.notifications(), 1 + 2);
    r.accept();
    r.rounds(&mut n, 1);
    assert_eq!(r.arrived(), ["set-up", "ready a/b#1", "ready a/b#2"]);
}

#[test]
fn what_is_over_by_then_is_not_sent() {
    let mut r = Rig::new();
    let mut n = r.notifier();
    r.rounds(&mut n, 1);
    r.refuse("/v1/notification", 503, "apns_unavailable", Some(5));
    r.set_pulls(pulls(1..=2));
    r.rounds(&mut n, 2);
    r.set_pulls(pulls(2..=2));
    r.accept();
    r.rounds(&mut n, 1);
    assert_eq!(r.arrived(), ["set-up", "ready a/b#2"]);
}

#[test]
fn many_at_once_become_one() {
    let mut r = Rig::new();
    let mut n = r.notifier();
    r.rounds(&mut n, 1);
    r.set_pulls(pulls(1..=6));
    r.rounds(&mut n, 4);
    assert_eq!(r.arrived(), ["set-up", "several 6"]);
}

/// The app says "7 pull requests", so that is what has to be counted. One can be new and red at the same time.
#[test]
fn counts_pull_requests_and_not_reasons() {
    let mut r = Rig::new();
    let mut n = r.notifier();
    r.choose(|c| c.reasons.extend(["new", "red"].map(|k| (k.into(), switched(true)))));
    r.rounds(&mut n, 1);
    r.refuse("/v1/notification", 503, "apns_unavailable", Some(5));
    r.gitea().repo("a/b").checks = check("failure");
    r.set_pulls(pulls(1..=3));
    r.rounds(&mut n, 2);
    r.accept();
    r.rounds(&mut n, 1);
    assert_eq!(r.arrived(), ["set-up", "several 3"]);
}

#[test]
fn drops_what_nobody_wants_any_more() {
    let mut r = Rig::new();
    let mut n = r.notifier();
    r.rounds(&mut n, 1);
    r.refuse("/v1/notification", 409, "device_unregistered", None);
    r.set_pulls(pulls(1..=1));
    r.rounds(&mut n, 2);
    r.accept();
    r.rounds(&mut n, 2);
    assert_eq!(r.arrived(), ["set-up"]);
}

#[test]
fn the_day_is_full() {
    let mut r = Rig::new();
    let mut n = r.notifier();
    r.rounds(&mut n, 1);
    r.refuse("/v1/notification", 429, "rate_limited", Some(7200));
    r.set_pulls(pulls(1..=1));
    r.rounds(&mut n, 2);
    r.accept();
    let before = r.notifications();
    r.rounds(&mut n, 60);
    assert_eq!(r.notifications(), before);
    assert!(r.told("problem") == "limit" && r.is_healthy());
    r.rounds(&mut n, 70);
    assert_eq!(r.arrived(), ["set-up", "ready a/b#1"]);
    assert_eq!(r.told("problem"), Value::Null);
}

#[test]
fn turned_off_and_on_again() {
    let mut r = Rig::new();
    let mut n = r.notifier();
    r.rounds(&mut n, 1);
    r.arrived();
    r.refuse("", 410, "unknown_address", None);
    r.rounds(&mut n, 1);
    let (relay, gitea, states) = (r.relay_server.count(""), r.gitea_server.count(""), r.states());
    r.set_pulls(pulls(1..=1));
    r.rounds(&mut n, 60);
    // Every five minutes at first, and Gitea has nothing to do with it.
    assert_eq!((r.relay_server.count("") - relay, r.gitea_server.count("")), (12, gitea));
    assert!(r.is_healthy());
    r.rounds(&mut n, 24 * 60);
    let later = r.relay_server.count("");
    r.rounds(&mut n, 120);
    assert_eq!(r.relay_server.count("") - later, 2);
    r.accept();
    r.rounds(&mut n, 60);
    // What happened meanwhile stays unsaid, but the app hears from it at once.
    assert_eq!(r.arrived(), nothing());
    assert!(r.states() > states);
    r.set_pulls(pulls(1..=2));
    r.rounds(&mut n, 2);
    assert_eq!(r.arrived(), ["ready a/b#2"]);
}

/// Whoever watches the log would otherwise get an alarm just because someone wants some quiet.
#[test]
fn a_sign_of_life_also_while_turned_off() {
    let mut r = Rig::new();
    let mut n = r.notifier();
    r.rounds(&mut n, 1);
    r.refuse("", 410, "unknown_address", None);
    r.rounds(&mut n, 30);
    let off = r.said().lines().filter(|l| *l == "Running. Notifications are turned off.").count();
    assert!((5..=6).contains(&off), "{off}");
    r.accept();
    r.rounds(&mut n, 10);
    assert_eq!(r.said().lines().last(), Some("Running. Open pull requests: 0."));
}

/// The app waits for it right after someone turns notifications on.
#[test]
fn reports_at_once_when_turned_on_again() {
    let mut r = Rig::new();
    let mut n = r.notifier();
    r.rounds(&mut n, 1);
    r.refuse("", 410, "unknown_address", None);
    r.rounds(&mut n, 1);
    r.accept();
    r.rounds(&mut n, 5);
    assert_eq!(r.states(), 2);
}

#[test]
fn blocked_means_once_a_day() {
    let mut r = Rig::new();
    let mut n = r.notifier();
    r.refuse("", 409, "device_blocked", None);
    r.rounds(&mut n, 24 * 60 - 1);
    assert_eq!((r.relay_server.count(""), r.gitea_server.count("")), (1, 0));
    assert!(!r.is_healthy());
    r.accept();
    r.rounds(&mut n, 2);
    assert_eq!(r.arrived(), ["set-up"]);
}

/// Without the choice nobody knows what is wanted.
#[test]
fn without_settings_nothing_is_sent() {
    let mut r = Rig::new();
    let mut n = r.notifier();
    let settings = r.relay().settings.clone();
    r.store_settings(None);
    r.rounds(&mut n, 2);
    assert_eq!(r.arrived(), nothing());
    assert!(r.gitea_server.count("") == 0 && r.said().contains("Open the app"));
    r.store_settings(Some(vec![1; 16_384]));
    r.rounds(&mut n, 1);
    assert!(r.gitea_server.count("") == 0 && r.told("problem") == "settings");
    r.store_settings(settings);
    r.rounds(&mut n, 1);
    assert_eq!(r.arrived(), ["set-up"]);
    assert_eq!(r.told("problem"), Value::Null);
}

#[test]
fn the_relay_is_gone() {
    let mut r = Rig::new();
    let mut n = r.notifier();
    r.rounds(&mut n, 1);
    r.refuse("", 502, "", None);
    let (relay, gitea) = (r.relay_server.count(""), r.gitea_server.count(""));
    r.rounds(&mut n, 60);
    assert!(r.relay_server.count("") - relay < 12 && r.gitea_server.count("") == gitea && !r.is_healthy());
    r.accept();
    r.rounds(&mut n, 16);
    assert!(r.is_healthy() && r.said().contains("Works again."));
}

/// Whoever controls the relay could put back an older choice.
#[test]
fn ignores_replayed_settings() {
    let mut r = Rig::new();
    let old = r.relay().settings.clone();
    r.choose(|c| c.reasons.extend([("ready".into(), switched(false))]));
    let mut n = r.notifier();
    r.rounds(&mut n, 1);
    r.store_settings(old);
    r.set_pulls(pulls(1..=1));
    r.rounds(&mut n, 3);
    assert_eq!(r.arrived(), ["set-up"]);
    assert_eq!(r.told("settings"), 2);
    // Not after a restart either.
    let mut again = r.notifier();
    r.rounds(&mut again, 3);
    assert_eq!(r.arrived(), nothing());
    assert_eq!(r.told("problem"), "settings");
}

// MARK: Two notifiers

#[test]
fn another_one_has_to_be_accepted_first() {
    let mut r = Rig::new();
    r.choose_with(Some(vec![9; 32]), |_| {});
    let mut n = r.notifier();
    r.rounds(&mut n, 1);
    assert_eq!(r.arrived(), ["new-sender"]);
    assert!(r.states() == 1 && !r.is_healthy());
    r.set_pulls(pulls(1..=1));
    r.rounds(&mut n, 59);
    // It must not cover up what the other one says.
    assert_eq!(r.arrived(), nothing());
    assert_eq!(r.states(), 1);
    r.rounds(&mut n, 2);
    assert_eq!(r.states(), 2);
    let own = json::bytes32(&r.senders()[0]).unwrap();
    r.choose_with(Some(own.into()), |_| {});
    r.rounds(&mut n, 1);
    // What still applies comes now.
    assert_eq!(r.arrived(), ["set-up", "ready a/b#1"]);
    assert!(r.is_healthy() && r.states() == 3);
    let all = r.senders();
    assert!(all.iter().all(|s| *s == all[0]));
}

/// It sends nothing until someone agrees. "Running." would be a lie.
#[test]
fn does_not_claim_to_run_before_it_was_accepted() {
    let mut r = Rig::new();
    let mut n = r.notifier();
    r.choose_with(Some(vec![7; 32]), |_| {});
    r.rounds(&mut n, 10);
    assert!(r.said().contains("Another notifier already uses this setup code.") && !r.said().contains("Running."));
}

// MARK: The state for the app

#[test]
fn reports_every_quarter_of_an_hour() {
    let mut r = Rig::new();
    let mut n = r.notifier();
    r.gitea().repo("a/b").labels = Some(vec!["bug".into(), "big".into()]);
    r.rounds(&mut n, 1);
    assert_eq!((r.told("account"), r.told("version"), r.told("problem"), r.told("settings")), (json!("leo"), json!("1.2.3"), Value::Null, json!(1)));
    assert_eq!(r.told("at"), r.now.unix());
    let c = r.told("catalog");
    assert_eq!(c["labels"], json!(["big", "bug"]));
    assert_eq!(c["reasons"].as_array().unwrap().iter().map(|r| r["key"].clone()).collect::<Vec<_>>(), ["ready", "red", "new"]);
    r.rounds(&mut n, 14);
    assert_eq!(r.states(), 1);
    r.rounds(&mut n, 1);
    assert_eq!(r.states(), 2);
}

#[test]
fn leaves_out_labels_that_do_not_fit() {
    let mut r = Rig::new();
    let mut n = r.notifier();
    r.gitea().repo("a/b").labels = Some((0..2000).map(|i| format!("label-number-{i}")).collect());
    r.rounds(&mut n, 1);
    let c = r.told("catalog");
    let labels = c["labels"].as_array().unwrap().len();
    assert!(labels > 300 && labels < 2000 && c["reasons"].as_array().unwrap().len() == 3);
}

// MARK: Gitea

#[test]
fn a_token_that_no_longer_works() {
    let mut r = Rig::new();
    let mut n = r.notifier();
    r.rounds(&mut n, 1);
    r.arrived();
    let account = r.gitea().tokens.remove("good").unwrap();
    r.gitea().tokens.insert("new".into(), account);
    r.rounds(&mut n, 1);
    assert_eq!(r.arrived(), ["access"]);
    assert!(r.told("problem") == "token" && !r.is_healthy());
    let before = r.gitea_server.count("");
    r.rounds(&mut n, 60);
    // Only one notification, and hardly any requests: Some servers lock out whoever keeps trying.
    assert_eq!(r.arrived(), nothing());
    assert!(r.gitea_server.count("") - before <= 5);
    r.set_pulls(pulls(1..=1));
    r.write("gitea-token", "new");
    r.rounds(&mut n, 1);
    assert!(r.told("problem") == Value::Null && r.is_healthy());
    r.rounds(&mut n, 1);
    assert_eq!(r.arrived(), ["ready a/b#1"]);
    // The next time it says so again.
    r.gitea().tokens.clear();
    r.rounds(&mut n, 1);
    assert_eq!(r.arrived(), ["access"]);
}

#[test]
fn a_token_that_does_not_fit() {
    for (scopes, problem) in [(vec!["all"], "too-many-scopes"), (vec!["read:issue"], "missing-scopes"), (vec!["read:issue", "read:repository", "public-only"], "public-only")] {
        let mut r = Rig::new();
        let mut n = r.notifier();
        r.gitea().scopes = scopes;
        r.rounds(&mut n, 1);
        assert_eq!(r.arrived(), ["access"]);
        assert!(r.told("problem") == problem && !r.is_healthy(), "{problem}: {}", r.told("problem"));
        // Not a single look with it.
        assert_eq!(r.gitea_server.count(""), r.gitea_server.count("/api/v1/token"));
    }
}

/// It would be refused again every minute, and nobody would find out.
#[test]
fn app_the_relay_does_not_know() {
    let mut r = Rig::new();
    let mut n = r.notifier();
    r.rounds(&mut n, 1);
    r.refuse("/v1/notification", 409, "unknown_app", None);
    r.set_pulls(pulls(1..=1));
    r.rounds(&mut n, 2);
    assert!(r.said().contains("A notification could not be sent, and it would not work later either."));
    let before = r.relay_server.count("/v1/notification");
    r.rounds(&mut n, 3);
    assert_eq!(r.relay_server.count("/v1/notification"), before);
}

#[test]
fn missing_and_empty_files() {
    let mut r = Rig::new();
    let mut n = r.notifier();
    let requests = |r: &Rig| (r.gitea_server.count(""), r.relay_server.count(""));
    fs::remove_file(r.folder.join("secrets/setup-code")).unwrap();
    r.rounds(&mut n, 1);
    assert_eq!(requests(&r), (0, 0));
    assert!(r.said().contains("Not connected to LGTM yet") && !r.is_healthy());
    r.write("setup-code", "lgtm-notifier://1/abc");
    r.rounds(&mut n, 1);
    assert_eq!(requests(&r), (0, 0));
    assert!(r.said().contains("does not hold a complete setup code"));
    r.write("setup-code", &r.code());
    r.write("gitea-token", " \n");
    r.now = r.now + 60.0;
    // Someone is about to paste it, so it does not wait the whole minute.
    assert_eq!(n.round(r.now) - r.now, 10.0);
    assert_eq!(requests(&r).0, 0);
    assert!(r.told("problem") == "token" && r.said().contains("secrets/gitea-token is empty"));
    r.write("gitea-token", "good");
    r.rounds(&mut n, 1);
    assert_eq!(r.arrived(), ["access", "set-up"]);
    assert!(r.is_healthy());
}

#[test]
fn gives_gitea_a_break() {
    let mut r = Rig::new();
    let mut n = r.notifier();
    r.rounds(&mut n, 1);
    r.gitea().down = Some(reply(503, ""));
    r.rounds(&mut n, 1);
    let before = r.gitea_server.count("/repos/search");
    // The look that fails still knows the list from before. From then on each one starts with it again.
    assert!(before == 1 && r.told("problem") == "gitea" && r.is_healthy());
    r.rounds(&mut n, 60);
    assert!(r.gitea_server.count("/repos/search") - before == 5 && !r.is_healthy());
    assert_eq!(r.arrived(), ["set-up"]);
    r.gitea().down = None;
    r.rounds(&mut n, 16);
    assert!(r.is_healthy());
}

#[test]
fn waits_as_long_as_gitea_wants() {
    let mut r = Rig::new();
    let mut n = r.notifier();
    r.rounds(&mut n, 1);
    r.gitea().down = Some(reply(429, "").with("Retry-After", 3600));
    r.rounds(&mut n, 1);
    let before = r.gitea_server.count("");
    r.gitea().down = None;
    r.rounds(&mut n, 59);
    assert_eq!(r.gitea_server.count(""), before);
    r.rounds(&mut n, 1);
    assert!(r.gitea_server.count("") > before && r.is_healthy());
}

/// Someone else sees other pull requests. Those are not new.
#[test]
fn another_account() {
    let mut r = Rig::new();
    let mut n = r.notifier();
    r.rounds(&mut n, 1);
    r.arrived();
    r.gitea().tokens.insert("mira".into(), (6, "mira"));
    r.write("gitea-token", "mira");
    // Only just opened, so its age does not give away that it is not news.
    let mut new = pull(3);
    new["created_at"] = json!(r.now.text());
    r.gitea().add("a/c", repo(vec![new]));
    r.rounds(&mut n, 3);
    assert_eq!(r.arrived(), nothing());
    assert_eq!(r.told("account"), "mira");
}

#[test]
fn another_setup_code() {
    let mut r = Rig::new();
    let mut n = r.notifier();
    r.rounds(&mut n, 1);
    r.relay().phone = Phone::new();
    r.choose(|_| {});
    r.write("setup-code", &r.code());
    r.set_pulls(pulls(1..=1));
    r.rounds(&mut n, 2);
    // A new beginning, also for the relay: the two codes cannot be linked by a key.
    assert_eq!(r.arrived(), ["set-up", "set-up"]);
    let all = r.senders();
    assert_ne!(all.first(), all.last());
}

// MARK: Set up with a QR code

impl Rig {
    /// What `lgtm-notifier pair` leaves behind.
    fn pair(&self, mark: &str) {
        Paired { code: SetupCode::parse(&self.code()).unwrap(), mark: mark.into(), at: self.now.unix() }.write(&self.config().state).unwrap();
    }
    fn without_file() -> Self {
        let r = Self::new();
        fs::remove_file(r.folder.join("secrets/setup-code")).unwrap();
        r
    }
}

#[test]
fn starts_as_soon_as_it_is_paired() {
    let mut r = Rig::without_file();
    let mut n = r.notifier();
    r.rounds(&mut n, 1);
    assert!(r.said().contains("Not connected to LGTM yet"));
    // An empty file is as good as none.
    r.write("setup-code", " \n");
    r.pair("one");
    r.rounds(&mut n, 1);
    assert_eq!((r.arrived(), r.told("pairing")), (vec!["set-up".to_owned()], json!("one")));
    // Still the same one after a restart.
    let mut again = r.notifier();
    r.rounds(&mut again, 1);
    assert_eq!((r.arrived().len(), r.told("pairing")), (0, json!("one")));
}

#[test]
fn a_second_time_with_the_same_iphone() {
    let mut r = Rig::without_file();
    r.pair("one");
    let mut n = r.notifier();
    r.rounds(&mut n, 2);
    let before = r.states();
    r.pair("two");
    r.rounds(&mut n, 1);
    // The app waits for this one, so it comes at once.
    assert_eq!((r.states(), r.told("pairing")), (before + 1, json!("two")));
    r.rounds(&mut n, 5);
    assert_eq!((r.states(), r.arrived()), (before + 1, vec!["set-up".to_owned()]));
}

#[test]
fn the_file_comes_before_the_qr_code() {
    let mut r = Rig::new();
    r.pair("one");
    let mut n = r.notifier();
    r.rounds(&mut n, 1);
    assert_eq!((r.arrived(), r.told("pairing")), (vec!["set-up".to_owned()], Value::Null));
    // Something wrong in there does not count as missing.
    r.write("setup-code", "nonsense");
    r.rounds(&mut n, 1);
    assert!(r.said().contains("does not hold a complete setup code"));
}

/// The other one still runs and writes to the same place.
#[test]
fn says_it_again_until_the_app_has_seen_it() {
    let mut r = Rig::without_file();
    r.choose_with(Some(vec![9; 32]), |_| {});
    r.pair("one");
    let mut n = r.notifier();
    r.rounds(&mut n, 10);
    assert_eq!((r.states(), r.told("pairing"), r.arrived()), (10, json!("one"), vec!["new-sender".to_owned()]));
    // After a quarter of an hour, nobody is looking any more. A restart does not change that.
    r.rounds(&mut n, 10);
    assert_eq!(r.states(), 14);
    let mut n = r.notifier();
    r.rounds(&mut n, 30);
    assert_eq!(r.states(), 15);
    // Looking more often does not mean saying it more often.
    r.pair("two");
    for _ in 0..12 {
        r.now = r.now + 15.0;
        n.round(r.now);
    }
    assert_eq!((r.states(), r.told("pairing")), (18, json!("two")));
}

#[test]
fn another_iphone_with_a_qr_code() {
    let mut r = Rig::without_file();
    r.pair("one");
    let mut n = r.notifier();
    r.rounds(&mut n, 1);
    r.relay().phone = Phone::new();
    r.choose(|_| {});
    r.pair("two");
    r.rounds(&mut n, 1);
    assert_eq!((r.arrived(), r.told("pairing")), (vec!["set-up".to_owned(), "set-up".to_owned()], json!("two")));
    let all = r.senders();
    assert_ne!(all.first(), all.last());
}

// MARK: Files and log

#[test]
fn a_broken_state_file_is_no_flood() {
    let mut r = Rig::new();
    let mut n = r.notifier();
    r.rounds(&mut n, 1);
    r.arrived();
    fs::write(r.folder.join("state/state.json"), "{").unwrap();
    r.set_pulls(pulls(1..=3));
    let mut again = r.notifier();
    r.rounds(&mut again, 3);
    assert_eq!(r.arrived(), ["set-up"]);
}

/// Otherwise it would send the same again and again after every restart.
#[test]
fn sends_nothing_if_it_cannot_remember() {
    let mut r = Rig::new();
    let mut n = r.notifier();
    fs::remove_dir(r.folder.join("state")).unwrap();
    r.rounds(&mut n, 2);
    assert_eq!(r.arrived(), nothing());
    assert!(r.said().contains("cannot write to its state folder") && !r.is_healthy());
    fs::create_dir(r.folder.join("state")).unwrap();
    r.rounds(&mut n, 1);
    assert_eq!(r.arrived(), ["set-up"]);
    assert!(r.is_healthy());
    assert_eq!(fs::metadata(r.folder.join("state/state.json")).unwrap().permissions().mode() & 0o777, 0o600);
}

#[test]
fn the_log_reveals_nothing() {
    let mut r = Rig::new();
    let mut n = r.notifier();
    *r.gitea() = fake::Gitea::new([("private/name", repo(pulls(1..=1)))]);
    r.rounds(&mut n, 1);
    r.gitea().repo("private/name").pulls = pulls(1..=2);
    r.rounds(&mut n, 12);
    r.gitea().down = Some(reply(0, ""));
    r.rounds(&mut n, 3);
    r.gitea().down = None;
    r.gitea().tokens.clear();
    r.rounds(&mut n, 20);
    r.refuse("", 410, "unknown_address", None);
    r.rounds(&mut n, 2);
    assert!(r.arrived().contains(&"ready private/name#2".to_owned()));
    let (said, address) = (r.said(), r.relay().phone.address.text());
    for secret in ["good", "private", "name#", "fix: t", "localhost", &address, address.trim_start_matches("pra_"), &r.code()] {
        assert!(!said.contains(secret), "the log contains something it must not");
    }
    // Someone reads this in a terminal.
    assert!(said.lines().count() < 20, "{said}");
}

/// Says it once, and again every hour.
#[test]
fn does_not_repeat_itself() {
    let mut r = Rig::new();
    let mut n = r.notifier();
    r.write("gitea-token", "");
    r.rounds(&mut n, 60);
    let count = |r: &Rig| r.said().matches("PROBLEM: secrets/gitea-token is empty.").count();
    assert_eq!(count(&r), 1);
    r.rounds(&mut n, 1);
    assert_eq!(count(&r), 2);
}

/// The internal address counts only for Gitea, and the token goes nowhere else.
#[test]
fn uses_the_internal_address() {
    let mut r = Rig::new();
    let world = r.gitea.clone();
    let inside = answering(None, move |q| world.lock().unwrap().answer(q));
    let c = Config { internal_address: Some(format!("http://localhost:{}", inside.port)), ..r.config() };
    let mut n = Notifier::new(c, trusting(&AUTHORITY.0), |_| None, Rc::new(|_| {}), "1", Duration::ZERO);
    r.rounds(&mut n, 1);
    assert_eq!(r.arrived(), ["set-up"]);
    assert!(inside.count("") > 0 && r.gitea_server.count("") == 0);
}

/// Without `CA_FILE`, and with a certificate for another name.
#[test]
fn a_certificate_that_does_not_fit() {
    let mut r = Rig::new();
    let mut n = Notifier::new(r.config(), Authorities::usual(), |_| None, Rc::new(|_| {}), "1", Duration::ZERO);
    r.rounds(&mut n, 1);
    assert!(r.relay_server.count("") == 0 && r.gitea_server.count("") == 0);
    let old = certificate("localhost", false, Some(false), net::VALID, Some(&AUTHORITY.0));
    let world = r.gitea.clone();
    r.gitea_server = answering(Some(&old), move |q| world.lock().unwrap().answer(q));
    r.write("setup-code", &r.code());
    let mut n = r.notifier();
    r.rounds(&mut n, 1);
    assert!(r.said().contains("subject alternative name") && r.told("problem") == "gitea" && r.gitea_server.count("") == 0);
}

// MARK: Messages

fn repo_file(path: &str) -> String {
    fs::read_to_string(Path::new(env!("CARGO_MANIFEST_DIR")).join("..").join(path)).unwrap()
}
fn access_errors() -> [AccessError; 7] {
    use AccessError::*;
    [InvalidAddress, Rejected, TooManyScopes, MissingScopes, PublicOnly, TooOld("1.26".into()), NotGitea]
}

/// The README explains every line that needs an explanation.
#[test]
fn the_readme_knows_every_problem() {
    let (readme, reason) = (repo_file("README.md"), || "x".to_owned());
    let mut all: Vec<Problem> = access_errors().into_iter().map(Problem::Access).collect();
    all.extend([
        Problem::BadSetting { name: "X", expected: "y" },
        Problem::MissingFile(SecretFile::Token),
        Problem::EmptyFile(SecretFile::SetupCode),
        Problem::UnreadableFile(SecretFile::SetupCode),
        Problem::BadSetupCode,
        Problem::BadToken,
        Problem::BadCertificates("x"),
        Problem::StateFolder,
        Problem::GiteaUnreachable(reason()),
        Problem::GiteaCertificate,
        Problem::GiteaWrongName,
        Problem::RelayUnreachable,
        Problem::RelayBlocked,
        Problem::SettingsMissing,
        Problem::SettingsUnreadable,
        Problem::SettingsTooNew,
        Problem::TwoWays,
        Problem::OnlyForNtfy("X"),
        Problem::MissingAddress,
        Problem::MissingFile(SecretFile::NtfyUrl),
        Problem::UnreadableFile(SecretFile::NtfyToken),
        Problem::BadNtfyUrl,
        Problem::BadNtfyToken,
        Problem::NtfyRefused,
        Problem::NotNtfy,
        Problem::NtfyCertificate,
        Problem::NtfyUnreachable(reason()),
    ]);
    let table: Vec<&str> = readme.lines().filter(|l| l.starts_with("| `")).flat_map(|l| l.split('`').skip(1).step_by(2)).collect();
    for text in all.iter().map(Problem::text) {
        // "…" stands for the part that differs.
        assert!(table.iter().any(|entry| entry.split('…').all(|part| text.contains(part.trim()))), "the README does not mention: {text}");
    }
}

/// Every message says what to do and fits what the app shows.
#[test]
fn every_access_error_has_a_word() {
    assert!(access_errors().into_iter().map(Problem::Access).all(|p| p.trouble().is_some() && !p.text().is_empty()));
    let text = Problem::Access(AccessError::TooOld("1.26\n<b>x".into())).text();
    assert!(!text.contains('\n') && !text.contains('<'));
}
