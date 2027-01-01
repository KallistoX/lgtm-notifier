//! The whole notifier with ntfy instead of LGTM. Gitea and ntfy are made up, see `real_ntfy.rs` for a real one. Only the clock is set by hand.

#[path = "common/gitea.rs"]
mod fake;
#[path = "common/net.rs"]
mod net;

use fake::{check, pull, pulls, repo};
use lgtm_notifier::{
    config::Config,
    date::Date,
    keys::{base64url, random},
    memory::Keeper,
    notifier::Notifier,
};
use net::{Reply, Server, answering, authority, certificate, reply, trusting};
use serde_json::{Value, json};
use std::{
    collections::BTreeSet,
    fs,
    path::PathBuf,
    rc::Rc,
    sync::{Arc, LazyLock, Mutex, MutexGuard},
    time::Duration,
};

static AUTHORITY: LazyLock<(net::Certificate, net::Certificate)> = LazyLock::new(|| {
    let ca = authority();
    let own = certificate("localhost", true, Some(false), net::VALID, Some(&ca));
    (ca, own)
});

#[derive(Default)]
struct Ntfy {
    /// The whole header it wants.
    login: Option<String>,
    /// Instead of taking a message.
    refusal: Option<Reply>,
    is_sick: bool,
    messages: Vec<Value>,
}
fn error(status: u16, code: u32) -> Reply {
    reply(status, json!({"code": code, "http": status, "error": "x"}).to_string())
}

struct Rig {
    folder: PathBuf,
    now: Date,
    gitea: Arc<Mutex<fake::Gitea>>,
    ntfy: Arc<Mutex<Ntfy>>,
    gitea_server: Server,
    ntfy_server: Server,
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
        let ntfy = Arc::new(Mutex::new(Ntfy::default()));
        let (g, n) = (gitea.clone(), ntfy.clone());
        let gitea_server = answering(Some(&AUTHORITY.1), move |q| g.lock().unwrap().answer(q));
        let ntfy_server = answering(Some(&AUTHORITY.1), move |q| {
            let mut n = n.lock().unwrap();
            match (q.method.as_str(), q.path.as_str()) {
                ("GET", "/v1/health") if n.is_sick => reply(502, ""),
                ("GET", "/v1/health") => reply(200, r#"{"healthy":true}"#),
                ("POST", "/") => {
                    if let Some(r) = &n.refusal {
                        return r.clone();
                    }
                    if n.login.as_deref() != q.header("Authorization") {
                        return error(if q.header("Authorization").is_some() { 401 } else { 403 }, 40301);
                    }
                    let m: Value = serde_json::from_slice(&q.body).unwrap();
                    n.messages.push(m.clone());
                    reply(200, json!({"id": "x", "event": "message", "topic": m["topic"]}).to_string())
                }
                _ => error(404, 40401),
            }
        });
        let rig = Self { folder, now: Date::read("2026-12-23T04:26:40Z").unwrap(), gitea, ntfy, gitea_server, ntfy_server, log: Arc::default() };
        rig.write("gitea-token", "good\n");
        rig.write("ntfy-url", &format!("https://localhost:{}/secret-topic\n", rig.ntfy_server.port));
        rig
    }
    fn gitea(&self) -> MutexGuard<'_, fake::Gitea> {
        self.gitea.lock().unwrap()
    }
    fn ntfy(&self) -> MutexGuard<'_, Ntfy> {
        self.ntfy.lock().unwrap()
    }
    fn set_pulls(&self, pulls: Vec<Value>) {
        self.gitea().repo("a/b").pulls = pulls;
    }
    fn write(&self, name: &str, text: &str) {
        fs::write(self.folder.join("secrets").join(name), text).unwrap();
    }
    fn delete(&self, name: &str) {
        fs::remove_file(self.folder.join("secrets").join(name)).unwrap();
    }
    fn refuse(&self, r: Reply) {
        self.ntfy().refusal = Some(r);
    }
    fn accept(&self) {
        self.ntfy().refusal = None;
    }

    fn base(&self) -> String {
        format!("https://localhost:{}", self.gitea_server.port)
    }
    /// What is in `compose.yaml`.
    fn notifier_with(&self, set: &[(&str, &str)]) -> Notifier {
        let folder = |f: &str| self.folder.join(f).display().to_string();
        let own = [("SECRETS_FOLDER", folder("secrets")), ("STATE_FOLDER", folder("state"))];
        let config = Config::read(|n| {
            let own = own.iter().find(|(k, _)| *k == n).map(|(_, v)| v.clone());
            own.or_else(|| set.iter().find(|(k, _)| *k == n).map(|(_, v)| v.to_string()))
        });
        let log = self.log.clone();
        let log = Rc::new(move |t: &str| log.lock().unwrap().push(t.to_owned()));
        Notifier::new(config.unwrap(), trusting(&AUTHORITY.0), |_| None, log, "1.2.3", Duration::ZERO)
    }
    fn notifier(&self, more: &[(&str, &str)]) -> Notifier {
        self.notifier_with(&[&[("GITEA_URL", self.base().as_str())], more].concat())
    }
    fn full(&self) -> Notifier {
        self.notifier(&[("DETAILS", "full")])
    }
    /// Goes on by a minute each time.
    fn rounds(&mut self, n: &mut Notifier, count: usize) {
        for _ in 0..count {
            self.now = self.now + 60.0;
            n.round(self.now);
        }
    }

    fn messages(&self) -> Vec<Value> {
        std::mem::take(&mut self.ntfy().messages)
    }
    /// The titles of what arrived since the last call.
    fn arrived(&self) -> Vec<String> {
        self.messages().iter().map(|m| m["title"].as_str().unwrap().to_owned()).collect()
    }
    fn is_healthy(&self) -> bool {
        Keeper::read(&self.folder.join("state")).and_then(|m| m.healthy_until).is_some_and(|t| t > self.now)
    }
    fn said(&self) -> String {
        self.log.lock().unwrap().join("\n")
    }
    fn sent(&self) -> usize {
        self.ntfy_server.requests().iter().filter(|r| r.method == "POST").count()
    }
}
const READY: &str = "Notifications ready";
const PROBLEM: &str = "lgtm-notifier has a problem";
const WORKS: &str = "ntfy works";
fn nothing() -> [&'static str; 0] {
    []
}

// MARK: What arrives

/// Whoever runs the server can read it, so it must not say which pull request it is, not even in the link.
#[test]
fn neutral_unless_someone_wants_more() {
    let mut r = Rig::new();
    let mut n = r.notifier(&[("EVENTS", "ready,failed,new")]);
    *r.gitea() = fake::Gitea::new([("private/name", repo(vec![]))]);
    r.rounds(&mut n, 1);
    r.gitea().repo("private/name").pulls = pulls(17..=17);
    r.rounds(&mut n, 2);
    r.gitea().repo("private/name").pulls = pulls(17..=28);
    r.rounds(&mut n, 2);
    let all = r.messages();
    assert_eq!(all[0]["title"], READY);
    assert_eq!((all[1]["title"].clone(), all[1]["message"].clone()), (json!("LGTM"), json!("A new pull request is waiting for you.")));
    assert_eq!(all[1]["click"], format!("{}/pulls", r.base()));
    assert_eq!(all[1]["topic"], "secret-topic");
    assert_eq!(all.last().unwrap()["message"], "Several pull requests are waiting for you.");
    let everything: String = r.ntfy_server.requests().iter().map(|q| format!("{} {}\n", q.path, String::from_utf8_lossy(&q.body))).collect();
    for word in ["private", "name\"", "17", "t1", "fix"] {
        let found = everything.replace(&r.gitea_server.port.to_string(), "").lines().any(|l| {
            let mut v: Value = serde_json::from_str(l.split_once(' ').unwrap().1).unwrap();
            // Random letters.
            v.as_object_mut().unwrap().remove("sequence_id");
            v.to_string().contains(word)
        });
        assert!(!found, "{word}");
    }
    // The topic is a password on many servers. In the address it would end up in access logs.
    assert!(r.ntfy_server.requests().iter().all(|q| q.path == "/"));
}

#[test]
fn everything_on_your_own_server() {
    let mut r = Rig::new();
    let mut n = r.notifier(&[("DETAILS", "full"), ("EVENTS", "ready, failed")]);
    r.rounds(&mut n, 1);
    r.set_pulls(pulls(1..=1));
    r.rounds(&mut n, 2);
    r.gitea().repo("a/b").checks = check("failure");
    r.rounds(&mut n, 2);
    let all = r.messages();
    let of = |m: &Value| (m["title"].as_str().unwrap().to_owned(), m["message"].as_str().unwrap().to_owned());
    assert_eq!(of(&all[1]), ("Ready to merge: a/b#1".into(), "t1\nChecks passed".into()));
    assert_eq!(of(&all[2]), ("Checks failed: a/b#1".into(), "t1\nFailed: ci".into()));
    assert_eq!(all[1]["click"], format!("{}/a/b/pulls/1", r.base()));
    assert_eq!(all.len(), 3);
    assert!(r.is_healthy());
}

#[test]
fn new_and_ready_at_once_is_one_notification() {
    let mut r = Rig::new();
    let mut n = r.notifier(&[("DETAILS", "full"), ("EVENTS", "ready, new")]);
    r.rounds(&mut n, 1);
    r.set_pulls(pulls(1..=1));
    r.rounds(&mut n, 3);
    assert_eq!(r.arrived(), [READY, "New and ready to merge: a/b#1"]);
}

#[test]
fn a_newer_one_replaces_the_older_one() {
    let mut r = Rig::new();
    let mut n = r.full();
    r.rounds(&mut n, 1);
    r.set_pulls(pulls(1..=2));
    r.rounds(&mut n, 2);
    // Also after a restart.
    let mut n = r.full();
    let mut changed = pull(1);
    changed["head"]["sha"] = json!("s9");
    r.set_pulls(vec![changed, pull(2)]);
    r.rounds(&mut n, 2);
    let all = r.messages();
    let ids: Vec<&str> = all.iter().map(|m| m["sequence_id"].as_str().unwrap()).collect();
    assert!(ids.len() == 4 && ids[1] == ids[3] && BTreeSet::from_iter(&ids).len() == 3);
    assert!(ids.iter().all(|i| i.len() <= 64 && i.bytes().all(|b| b.is_ascii_alphanumeric() || b"-_".contains(&b))));
}

#[test]
fn nothing_twice_after_a_restart() {
    let mut r = Rig::new();
    let mut n = r.full();
    r.set_pulls(pulls(1..=1));
    r.rounds(&mut n, 3);
    r.set_pulls(pulls(1..=2));
    r.rounds(&mut n, 2);
    assert_eq!(r.arrived(), [READY, "Ready to merge: a/b#2"]);
    let mut n = r.full();
    r.rounds(&mut n, 3);
    assert_eq!(r.arrived(), nothing());
}

/// Gitea does not care about upper and lower case in the name.
#[test]
fn repositories_and_labels_from_the_settings() {
    let mut r = Rig::new();
    let mut labelled = pull(5);
    labelled["labels"] = json!([{"name": "auto merge"}]);
    *r.gitea() = fake::Gitea::new([("a/b", repo(vec![])), ("Big/Quiet", repo(vec![])), ("a/own", repo(vec![]))]);
    let set = [("DETAILS", "full"), ("REPOS", "big/quiet=hidden, a/own=mine"), ("AUTOMERGE_LABELS", "auto merge")];
    let mut n = r.notifier(&set);
    r.rounds(&mut n, 1);
    for name in ["a/b", "Big/Quiet", "a/own"] {
        r.gitea().repo(name).pulls = pulls(1..=1);
    }
    r.gitea().repo("a/b").pulls.push(labelled);
    r.rounds(&mut n, 3);
    let mut n = r.notifier(&set);
    r.gitea().repo("Big/Quiet").pulls = pulls(1..=2);
    r.rounds(&mut n, 3);
    assert_eq!(r.arrived(), [READY, "Ready to merge: a/b#1"]);
}

// MARK: Signing in

#[test]
fn with_a_token_or_a_password() {
    // "phil:pass word"
    for (file, header) in [("tk_abc\n", "Bearer tk_abc"), ("phil:pass word\n", "Basic cGhpbDpwYXNzIHdvcmQ=")] {
        let mut r = Rig::new();
        r.ntfy().login = Some(header.into());
        r.write("ntfy-token", file);
        let mut n = r.full();
        r.rounds(&mut n, 1);
        assert_eq!(r.arrived(), [READY]);
        // It belongs to ntfy only, and the token for Gitea only to Gitea.
        assert!(r.gitea_server.requests().iter().all(|q| q.header("Authorization") == Some("token good")));
        assert!(r.ntfy_server.requests().iter().all(|q| q.header("Authorization") == Some(header)));
    }
}

#[test]
fn ntfy_wants_a_login() {
    let mut r = Rig::new();
    r.ntfy().login = Some("Bearer tk_right".into());
    let mut n = r.full();
    r.rounds(&mut n, 1);
    assert!(r.said().contains("ntfy does not let the notifier send to this topic") && !r.is_healthy());
    let before = r.sent();
    r.rounds(&mut n, 119);
    // Once an hour, because some servers lock out whoever keeps trying.
    assert_eq!(r.sent() - before, 1);
    assert!(!r.said().contains("Works again") && !r.said().contains("Running") && !r.is_healthy(), "{}", r.said());
    r.write("ntfy-token", "tk_wrong");
    r.rounds(&mut n, 1);
    assert_eq!(r.arrived(), nothing());
    // Used at once.
    r.set_pulls(pulls(1..=1));
    r.write("ntfy-token", "tk_right");
    r.rounds(&mut n, 1);
    assert_eq!(r.arrived(), [WORKS, READY]);
    assert!(r.is_healthy() && r.said().contains("Works again."));
}

/// A restart does not make it healthy while nothing gets through.
#[test]
fn stays_broken_after_a_restart() {
    let mut r = Rig::new();
    let mut n = r.full();
    r.rounds(&mut n, 1);
    r.refuse(error(403, 40301));
    r.set_pulls(pulls(1..=1));
    r.rounds(&mut n, 2);
    assert!(!r.is_healthy());
    r.set_pulls(vec![]);
    let mut n = r.full();
    r.rounds(&mut n, 2);
    assert!(!r.is_healthy());
    r.accept();
    r.rounds(&mut n, 60);
    assert_eq!(r.arrived(), [READY, WORKS]);
    assert!(r.is_healthy());
}

// MARK: ntfy does not take it

#[test]
fn keeps_what_ntfy_did_not_take() {
    for refusal in [reply(502, ""), error(500, 50001), error(429, 42908), reply(0, "")] {
        let mut r = Rig::new();
        let mut n = r.full();
        r.rounds(&mut n, 1);
        let status = refusal.status;
        r.refuse(refusal);
        r.set_pulls(pulls(1..=2));
        r.rounds(&mut n, 4);
        assert!(r.said().contains("Cannot send through ntfy (") && r.is_healthy(), "{status}");
        r.set_pulls(pulls(2..=3));
        r.accept();
        r.rounds(&mut n, 20);
        // What is over by then is not sent.
        assert_eq!(r.arrived(), [READY, "Ready to merge: a/b#2", "Ready to merge: a/b#3"], "{status}");
        assert!(r.said().contains("Works again."));
    }
}

#[test]
fn less_and_less_often_while_it_is_down() {
    let mut r = Rig::new();
    let mut n = r.full();
    r.rounds(&mut n, 1);
    r.refuse(reply(502, ""));
    r.ntfy().is_sick = true;
    r.set_pulls(pulls(1..=1));
    let before = r.ntfy_server.count("");
    r.rounds(&mut n, 120);
    let asked = r.ntfy_server.count("") - before;
    assert!((8..=14).contains(&asked), "{asked}");
    assert!(!r.is_healthy());
    assert!(r.said().lines().count() < 8, "{}", r.said());
}

/// For example when the number of messages for today is used up. Looks fine from outside, but nobody hears anything.
#[test]
fn healthy_but_takes_nothing() {
    let mut r = Rig::new();
    let mut n = r.full();
    r.rounds(&mut n, 1);
    r.refuse(error(429, 42908));
    r.set_pulls(pulls(1..=1));
    r.rounds(&mut n, 120);
    assert!(!r.is_healthy() && !r.said().contains("Works again."), "{}", r.said());
    let count = r.said().matches("PROBLEM").count();
    assert!(count <= 3, "{count}");
    r.accept();
    r.rounds(&mut n, 16);
    assert!(r.is_healthy() && r.said().contains("Works again."));
    assert_eq!(r.arrived(), [READY, "Ready to merge: a/b#1"]);
}

#[test]
fn waits_as_long_as_ntfy_wants() {
    let mut r = Rig::new();
    let mut n = r.full();
    r.rounds(&mut n, 1);
    r.refuse(error(429, 42901).with("Retry-After", 7200));
    r.set_pulls(pulls(1..=1));
    r.rounds(&mut n, 2);
    r.accept();
    let before = r.ntfy_server.count("");
    r.rounds(&mut n, 119);
    assert_eq!(r.ntfy_server.count(""), before);
    r.rounds(&mut n, 2);
    assert_eq!(r.arrived(), [READY, "Ready to merge: a/b#1"]);
}

/// Otherwise the login would go to wherever it points, and a login page would count as "sent".
#[test]
fn something_else_answers() {
    for refusal in [reply(302, "").with("Location", "https://localhost:1/"), reply(200, "<html>Sign in"), reply(404, ""), error(404, 40401)] {
        let mut r = Rig::new();
        r.refuse(refusal);
        let mut n = r.full();
        r.rounds(&mut n, 2);
        assert!(r.said().contains("There is no ntfy at the address") && !r.is_healthy());
        r.accept();
        r.rounds(&mut n, 60);
        assert_eq!(r.arrived(), [WORKS, READY]);
    }
}

#[test]
fn a_name_that_ntfy_needs_itself() {
    let mut r = Rig::new();
    r.refuse(error(400, 40010));
    let mut n = r.full();
    r.rounds(&mut n, 1);
    assert!(r.said().contains("some names are taken by ntfy itself") && !r.is_healthy());
}

/// It would be refused again every minute.
#[test]
fn a_message_ntfy_does_not_understand() {
    let mut r = Rig::new();
    let mut n = r.full();
    r.rounds(&mut n, 1);
    r.refuse(error(400, 40017));
    r.set_pulls(pulls(1..=1));
    r.rounds(&mut n, 2);
    let before = r.sent();
    r.rounds(&mut n, 5);
    assert!(r.sent() == before && r.said().contains("Please report this"));
}

// MARK: Who hears about problems

#[test]
fn a_token_that_no_longer_works() {
    let mut r = Rig::new();
    let mut n = r.full();
    r.rounds(&mut n, 1);
    r.arrived();
    let account = r.gitea().tokens.remove("good").unwrap();
    r.rounds(&mut n, 1);
    let m = r.messages();
    assert!(m.len() == 1 && m[0]["title"] == PROBLEM && m[0]["message"].as_str().unwrap().starts_with("Gitea does not accept the token."));
    // Once a day, also after a restart.
    r.rounds(&mut n, 12 * 60);
    let mut n = r.full();
    r.rounds(&mut n, 11 * 60);
    assert_eq!(r.arrived(), nothing());
    r.rounds(&mut n, 2 * 60);
    assert_eq!(r.arrived(), [PROBLEM]);
    r.gitea().tokens.insert("good".into(), account);
    r.rounds(&mut n, 20);
    let m = r.messages();
    assert!(m.len() == 1 && m[0]["message"] == "Works again.");
    r.rounds(&mut n, 20);
    assert_eq!(r.arrived(), nothing());
}

#[test]
fn gitea_is_gone() {
    let mut r = Rig::new();
    let mut n = r.full();
    r.rounds(&mut n, 1);
    r.arrived();
    // A restart of Gitea is no news.
    r.gitea().down = Some(reply(503, ""));
    r.rounds(&mut n, 40);
    r.gitea().down = None;
    r.rounds(&mut n, 20);
    assert_eq!(r.arrived(), nothing());
    r.gitea().down = Some(reply(503, ""));
    r.rounds(&mut n, 58);
    assert_eq!(r.arrived(), nothing());
    r.rounds(&mut n, 10);
    let m = r.messages();
    assert!(m.len() == 1 && m[0]["message"] == "Cannot read from Gitea (HTTP 503). Trying again.");
    r.gitea().down = None;
    r.rounds(&mut n, 20);
    assert_eq!(r.arrived(), ["lgtm-notifier"]);
}

// MARK: Which way

#[test]
fn both_ways_or_none() {
    let mut r = Rig::new();
    let mut n = r.full();
    r.write("setup-code", "lgtm-notifier://1/abc");
    r.rounds(&mut n, 1);
    assert!(r.said().contains("holds both setup-code and ntfy-url") && r.ntfy_server.count("") == 0 && !r.is_healthy());
    // An empty one does not count.
    r.write("setup-code", "\n");
    r.rounds(&mut n, 1);
    assert_eq!(r.arrived(), [READY]);
    r.delete("setup-code");
    r.delete("ntfy-url");
    r.rounds(&mut n, 1);
    assert!(r.said().contains("secrets/ntfy-url is missing"));
    let mut n = r.notifier_with(&[]);
    r.rounds(&mut n, 1);
    assert!(r.said().contains("Not connected to LGTM yet"));
}

#[test]
fn settings_that_do_not_belong_to_the_way() {
    let mut r = Rig::new();
    let mut n = r.notifier_with(&[("DETAILS", "full")]);
    r.rounds(&mut n, 1);
    assert!(r.said().contains("GITEA_URL is missing") && r.gitea_server.count("") == 0);
    let code = fs::read_to_string(concat!(env!("CARGO_MANIFEST_DIR"), "/../samples/setup-code-v1.txt")).unwrap();
    r.delete("ntfy-url");
    r.write("setup-code", &code);
    let mut n = r.full();
    r.rounds(&mut n, 1);
    assert!(r.said().contains("GITEA_URL only counts with ntfy") && r.gitea_server.count("") == 0);
}

#[test]
fn files_that_do_not_fit() {
    for (file, text, expected) in [("ntfy-url", "http://localhost/a", "does not hold the address of a topic"), ("ntfy-token", "hunter2", "does not hold a login")] {
        let mut r = Rig::new();
        r.write(file, text);
        let mut n = r.full();
        r.rounds(&mut n, 1);
        assert!(r.said().contains(expected) && r.ntfy_server.count("") == 0 && !r.said().contains(text), "{}", r.said());
    }
}

#[test]
fn another_topic_and_another_gitea() {
    let mut r = Rig::new();
    let mut n = r.full();
    r.rounds(&mut n, 1);
    r.set_pulls(pulls(1..=1));
    r.write("ntfy-url", &format!("https://localhost:{}/other", r.ntfy_server.port));
    r.rounds(&mut n, 2);
    let m = r.messages();
    assert_eq!(
        m.iter().map(|m| (m["topic"].as_str().unwrap(), m["title"].as_str().unwrap())).collect::<Vec<_>>(),
        [("secret-topic", READY), ("other", READY), ("other", "Ready to merge: a/b#1")]
    );
    // What is open in another one is no news.
    let world = Arc::new(Mutex::new(fake::Gitea::new([("a/b", repo(pulls(7..=8)))])));
    r.gitea_server = answering(Some(&AUTHORITY.1), move |q| world.lock().unwrap().answer(q));
    let mut n = r.full();
    r.rounds(&mut n, 3);
    assert_eq!(r.arrived(), [READY]);
}

#[test]
fn the_log_reveals_nothing() {
    let mut r = Rig::new();
    r.ntfy().login = Some("Bearer tk_right".into());
    r.write("ntfy-token", "tk_right");
    *r.gitea() = fake::Gitea::new([("private/name", repo(vec![]))]);
    let mut n = r.notifier(&[("DETAILS", "full"), ("REPOS", "private/name=all")]);
    r.rounds(&mut n, 1);
    r.gitea().repo("private/name").pulls = pulls(1..=1);
    r.rounds(&mut n, 3);
    assert_eq!(r.arrived().len(), 2);
    for refusal in [reply(502, ""), error(403, 40301), reply(302, ""), error(400, 40017)] {
        r.refuse(refusal);
        let next = r.gitea().repo("private/name").pulls.len() as i64 + 1;
        r.gitea().repo("private/name").pulls = pulls(1..=next);
        r.rounds(&mut n, 3);
        r.accept();
        r.rounds(&mut n, 61);
    }
    let said = r.said();
    assert!(["Cannot send", "does not let", "no ntfy", "Please report"].iter().all(|p| said.contains(p)), "{said}");
    for secret in ["good", "tk_", "secret-topic", "private", "t1", "localhost"] {
        assert!(!said.contains(secret), "the log contains something it must not");
    }
}
