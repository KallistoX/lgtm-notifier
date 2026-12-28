//! The finished image, set up the way the README says. Only runs in `tools/end-to-end`, which also starts the containers. This side plays the iPhone and the
//! person who uses Gitea. With two notifiers, both have to get through every step, and to send the same.

#[path = "common/iphone.rs"]
mod iphone;
#[path = "common/throwaway_gitea.rs"]
mod throwaway_gitea;

use base64::{Engine, engine::general_purpose::STANDARD};
use iphone::{IPhone, Scanned};
use lgtm_notifier::{authorities::Authorities, http::Client};
use serde_json::{Value, json};
use std::{
    collections::{BTreeMap, BTreeSet},
    env, fs,
    path::PathBuf,
    thread::sleep,
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};
use throwaway_gitea::{ThrowawayGitea, eventually};
use ureq::http::Method;

const GITEA: &str = "git.test";
const EXACT: [&str; 2] = ["read:repository", "read:issue"];
/// Up to five looks.
const PATIENCE: Duration = Duration::from_secs(75);

struct Stand {
    gitea: ThrowawayGitea,
    iphone: IPhone,
    /// One for each notifier.
    relays: Vec<String>,
    /// For what only the test may ask the stand-in for the relay.
    inside: Client,
    /// Shared with `run.sh`.
    folder: PathBuf,
}
impl Stand {
    fn new() -> Self {
        let relays = env::var("LGTM_RELAYS").unwrap_or("relay.test".into()).split(' ').map(str::to_owned).collect();
        let inside = Client::new("http://127.0.0.1:8081", &Authorities::usual(), |_| None).unwrap();
        let s = Self { gitea: ThrowawayGitea::start("end-to-end"), iphone: IPhone::new(), relays, inside, folder: env::var("LGTM_STAND").expect("LGTM_STAND").into() };
        let port = s.gitea.base.rsplit(':').next().unwrap();
        assert!(eventually(40, || s.inside.send(Method::PUT, "/gitea", &[], Some(port.as_bytes())).is_ok_and(|a| a.status == 204)), "The relay does not start");
        s
    }

    /// Under its name only once it is whole.
    fn write(&self, name: &str, text: &str) {
        let new = self.folder.join(format!("{name}.new"));
        fs::write(&new, text).unwrap();
        fs::rename(new, self.folder.join(name)).unwrap();
    }
    /// Something only the machine with the containers can do.
    fn host(&self, word: &str) -> String {
        let answer = self.folder.join("answer");
        let _ = fs::remove_file(&answer);
        self.write("ask", word);
        assert!(eventually(240, || answer.exists()), "No answer to {word}");
        fs::read_to_string(answer).unwrap().trim().to_owned()
    }
    fn put(&self, path: &str, body: &[u8]) {
        assert_eq!(self.inside.send(Method::PUT, path, &[], Some(body)).unwrap().status, 204);
    }
    /// The settings in the app. Without `red`, nothing is chosen.
    fn choose(&self, number: i64, red: Option<bool>) {
        let red = red.map(|on| json!({"red": {"isOn": on, "labels": {"kind": "all", "labels": [], "unlabeled": false}, "delay": 0}}));
        let choice = json!({"reasons": red.unwrap_or(json!({})), "repoLevels": {}, "evenIfHidden": [], "automaticLabels": []});
        self.put("/settings", &self.iphone.settings(number, &choice));
    }
    /// Pasted, so with a line break.
    fn new_token(&self, name: &str, scopes: &[&str]) -> String {
        let token = self.gitea.token(name, scopes);
        self.write("gitea-token", &format!("{token}\n"));
        token
    }
    fn check(&self, number: i64, state: &str) {
        let pull = self.gitea.perform("GET", &format!("repos/dom/a/pulls/{number}"), Value::Null);
        self.gitea.perform("POST", &format!("repos/dom/a/statuses/{}", pull["head"]["sha"].as_str().unwrap()), json!({"context": "ci", "state": state}));
    }
    fn open(&self, title: &str, branch: &str) {
        let change = json!({"content": "eA==", "message": "x", "branch": "main", "new_branch": branch});
        self.gitea.perform("POST", &format!("repos/dom/a/contents/{branch}.txt"), change);
        self.gitea.perform("POST", "repos/dom/a/pulls", json!({"title": title, "head": branch, "base": "main"}));
    }

    // What has arrived at one of the relays.

    fn arrived(&self, relay: &str, what: &str) -> Vec<Value> {
        let all: Value = serde_json::from_slice(&self.inside.get(&format!("/{relay}"), &[]).unwrap().body).unwrap();
        all[what].as_array().unwrap().clone()
    }
    fn states(&self, relay: &str) -> Vec<Value> {
        let open = |s: &Value| self.iphone.state(&STANDARD.decode(s.as_str().unwrap()).unwrap()).expect("a state for this iPhone");
        self.arrived(relay, "states").iter().map(|s| serde_json::from_slice(&open(s)).unwrap()).collect()
    }
    /// Of the last state.
    fn state(&self, relay: &str, field: &str) -> Option<Value> {
        self.states(relay).last().map(|s| s[field].clone())
    }
    fn shown(&self, message: &Value) -> String {
        let now = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_secs();
        self.iphone.shown(message["payload"].as_str().unwrap(), now as i64).unwrap_or("unreadable".into())
    }
    fn messages(&self, relay: &str) -> Vec<String> {
        self.arrived(relay, "messages").iter().map(|m| self.shown(m)).collect()
    }
    /// What Gitea was asked for.
    fn asked(&self, relay: &str) -> Vec<String> {
        self.arrived(relay, "asked").iter().map(|a| a.as_str().unwrap().to_owned()).collect()
    }

    fn wait(&self, what: &str, done: impl Fn(&str) -> bool) {
        let (began, mut took) = (Instant::now(), vec![]);
        for relay in &self.relays {
            while !done(relay) {
                assert!(began.elapsed() < PATIENCE, "{what} did not happen at {relay}. Arrived: {:?}. Log: {}", self.messages(relay), self.host("log"));
                sleep(Duration::from_millis(500));
            }
            took.push(began.elapsed().as_secs().to_string());
        }
        println!("STEP {what}: {} s", took.join(" and "));
    }
    fn is_every(&self, health: &str) -> bool {
        let all = self.host("health");
        all.lines().count() == self.relays.len() && all.lines().all(|h| h == health)
    }
    /// New containers, as after an update, maybe with another image. The volumes stay.
    fn recreate(&self, what: &str) {
        let before: BTreeMap<&str, usize> = self.relays.iter().map(|r| (r.as_str(), self.states(r).len())).collect();
        self.host("recreate");
        self.wait(what, |r| self.states(r).len() > before[r]);
    }
}
/// Not which one, because that would end up in a log as well.
fn holds_none_of(log: &str, secrets: &[&str]) {
    for (n, secret) in secrets.iter().enumerate() {
        assert!(!log.contains(secret), "Number {} of what nobody may see is in it", n + 1);
    }
}

#[test]
#[ignore = "only in tools/end-to-end"]
fn with_the_image() {
    let s = Stand::new();
    s.open("feat: marmalade", "c");
    s.choose(1, Some(false));
    let old = s.new_token("one", &EXACT);
    let codes: Vec<String> = s.relays.iter().map(|r| s.iphone.code(r, GITEA)).collect();
    for (relay, code) in s.relays.iter().zip(&codes) {
        s.write(&format!("setup-code-{relay}"), &format!("{code}\n"));
    }
    s.host("up");
    s.wait("1 set up", |r| s.messages(r) == ["set-up"]);
    s.wait("2 state", |r| s.state(r, "account") == Some(json!("leo")));
    s.wait("3 healthy", |_| s.is_every("healthy"));

    s.check(1, "success");
    s.wait("4 ready", |r| s.messages(r).len() > 1);
    for r in &s.relays {
        assert_eq!(s.messages(r), ["set-up", "ready dom/a#1 x"]);
    }

    s.recreate("5 recreated");

    // Another pull request gets merged, so Gitea checks this one again.
    s.check(2, "success");
    assert!(eventually(40, || s.gitea.ask("dom", "POST", "repos/dom/a/pulls/2/merge", json!({"Do": "merge"})).0 == 200));
    s.choose(2, Some(true));
    s.wait("6 new settings", |r| s.state(r, "settings") == Some(json!(2)));
    // Turning a reason on is no news either.
    s.check(1, "failure");
    s.wait("7 red", |r| s.messages(r).last().is_some_and(|m| m.starts_with("red dom/a#1")));
    // Whether the merged one was ready for a moment depends on when a notifier looked.
    let is_about_the_merged_one = |m: &String| m.contains("#2");
    for r in &s.relays {
        let messages: Vec<String> = s.messages(r).into_iter().filter(|m| !is_about_the_merged_one(m)).collect();
        assert_eq!(messages, ["set-up", "ready dom/a#1 x", "red dom/a#1 x"]);
    }

    s.gitea.perform_as("leo", "DELETE", "users/leo/tokens/one", Value::Null);
    s.wait("8 token gone", |r| s.messages(r).last().is_some_and(|m| m == "access"));
    // The state goes out right after the notification, so it can arrive a moment later.
    s.wait("8 state says so", |r| s.state(r, "problem") == Some(json!("token")));
    s.wait("9 unhealthy", |_| s.is_every("unhealthy"));
    // And once more, or back. It knows that it has already told about the token.
    s.recreate("9 recreated");
    s.new_token("two", &EXACT);
    s.host("token");
    s.wait("10 new token", |r| s.state(r, "problem") == Some(Value::Null));
    s.wait("11 healthy", |_| s.is_every("healthy"));
    for r in &s.relays {
        assert_eq!(s.messages(r).iter().filter(|m| *m == "access").count(), 1);
        // The app still sees the same notifier.
        assert_eq!(s.states(r).iter().map(|v| v["id"].as_str().unwrap().to_owned()).collect::<BTreeSet<_>>().len(), 1);
    }
    // One that may do too little.
    s.new_token("three", &["read:issue"]);
    s.host("token");
    s.wait("12 too few scopes", |r| s.state(r, "problem") == Some(json!("missing-scopes")));
    for r in &s.relays {
        assert_eq!(s.messages(r).last().unwrap(), "access");
    }
    let token = s.new_token("four", &EXACT);
    s.host("token");
    s.wait("13 enough scopes", |r| s.state(r, "problem") == Some(Value::Null));

    // By now it only asks for what changed.
    let known: BTreeMap<&str, usize> = s.relays.iter().map(|r| (r.as_str(), s.asked(r).len())).collect();
    let asked_since = |r: &str| s.asked(r).split_off(known[r]);
    s.wait("14 only changes", |r| asked_since(r).iter().any(|a| a.contains("since=")));
    s.open("fix: later", "d");
    s.check(3, "success");
    s.wait("15 a new one", |r| s.messages(r).last().is_some_and(|m| m.starts_with("ready dom/a#3")));
    for r in &s.relays {
        let everything: Vec<String> = asked_since(r).into_iter().filter(|a| a.contains("/repos/search?") || a.contains("owner=") && !a.contains("since=")).collect();
        assert_eq!(everything, [""; 0]);
        assert!(!s.messages(r).contains(&"unreadable".into()));
    }

    // Everything about the notifications, also what replaces what and until when it counts. Both have the same keys, so it has to be the same.
    let sent = |r: &String| -> Vec<String> {
        let all = s.arrived(r, "messages").into_iter().map(|m| (s.shown(&m), m));
        all.filter(|(shown, _)| !is_about_the_merged_one(shown))
            .map(|(shown, m)| format!("{shown} {} {}", m["collapse_id"].as_str().unwrap(), m["ttl"].as_i64().unwrap()))
            .collect()
    };
    let first = sent(&s.relays[0]);
    for r in &s.relays[1..] {
        assert_eq!(sent(r), first);
    }
    println!("STEP sent: {} each, {} notifiers", first.len(), s.relays.len());

    let log = s.host("log");
    assert!(log.contains("Works again.") && log.contains("Running."));
    let address = s.iphone.address();
    let mut secrets: Vec<&str> = codes.iter().map(String::as_str).collect();
    secrets.extend([&old, &token, &address, "dom/a", "marmalade"]);
    holds_none_of(&log, &secrets);
    println!("STEP log: {}", log.replace('\n', " / "));
}

/// Starts with nothing but the token. The app only gets what is on the screen of the machine, and everything after that has to happen on its own.
#[test]
#[ignore = "only in tools/end-to-end"]
fn with_a_qr_code() {
    let s = Stand::new();
    let (relay, token) = (s.relays[0].as_str(), s.new_token("one", &EXACT));
    let code = s.iphone.code(relay, GITEA);
    s.choose(1, None);

    s.host("up");
    s.wait("1 asks for a setup code", |_| {
        let asks = |l: &str| l.split_once("PROBLEM: Not connected to LGTM yet.").is_some_and(|(_, how)| how.contains(" docker compose exec lgtm-notifier /lgtm-notifier pair"));
        s.host("log").lines().any(asks)
    });
    let screen = s.host("pair");
    // No colors without a terminal. Compose may add colored lines of its own.
    let picture: Vec<&str> = screen.lines().filter(|l| l.contains('▀')).collect();
    assert!(picture.len() > 15 && !picture.iter().any(|l| l.contains('\u{1b}')));
    let scanned = Scanned::read(screen.lines().find(|l| l.starts_with("lgtm-notifier://")).unwrap()).unwrap();
    // This side does not know the authority of the relay, so it takes the entrance for the test.
    s.put(&format!("/pairing/{}", scanned.mailbox()), &scanned.sealed(&code));
    let end = s.host("paired");
    assert!(end.contains("Connected to https://git.test.") && end.ends_with("result 0"), "{end}");
    println!("STEP 2 paired");

    s.wait("3 the app sees it", |r| s.state(r, "pairing") == Some(json!(scanned.mark())));
    s.wait("4 first notification", |r| s.messages(r).contains(&"set-up".into()));
    let log = s.host("log");
    assert!(log.contains("Works again.") || log.contains("Running."));
    let (mailbox, mark) = (scanned.mailbox(), scanned.mark());
    holds_none_of(&log, &[&mailbox, &mark, &scanned.public_key(), &code, &token, &s.iphone.address(), "lgtm-notifier://"]);
    holds_none_of(&end, &[&mailbox, &mark, &code, &token]);
}
