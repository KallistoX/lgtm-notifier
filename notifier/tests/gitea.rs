//! What the notifier makes of the answers of a Gitea as a whole. What a single answer means is in `cases/reading`.

#[path = "common/gitea.rs"]
mod fake;
#[path = "common/net.rs"]
mod net;

use fake::{check, pull, pulls, repo};
use lgtm_notifier::{
    authorities::Authorities,
    date::Date,
    gitea::{AccessError, Account, Gitea, GiteaError, Pause, Snapshot},
    http::Failure,
    renamed::Meant,
    rules::loading::LoadError,
    settings::{Choice, RepoLevel},
};
use net::{Reply, Request, Server, answering, reply};
use serde_json::json;
use std::{
    collections::BTreeSet,
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};

struct Rig {
    world: Arc<Mutex<fake::Gitea>>,
    server: Server,
    gitea: Gitea,
    meant: Meant,
    now: Date,
}
fn connected(server: &Server, path: &str) -> Gitea {
    Gitea::new(&format!("http://localhost:{}{path}", server.port), "good", &Authorities::usual(), |_| None, Duration::ZERO).unwrap()
}
fn rig(world: fake::Gitea) -> Rig {
    let world = Arc::new(Mutex::new(world));
    let w = world.clone();
    let server = answering(None, move |r| w.lock().unwrap().answer(r));
    Rig { gitea: connected(&server, ""), world, server, meant: Meant::default(), now: Date(0.0) }
}
impl Rig {
    fn change(&self, f: impl FnOnce(&mut fake::Gitea)) {
        f(&mut self.world.lock().unwrap());
    }
    /// A minute later.
    fn look(&mut self) -> Snapshot {
        self.look_with(&Choice::default())
    }
    fn look_with(&mut self, choice: &Choice) -> Snapshot {
        self.now = self.now + 60.0;
        let s = self.gitea.snapshot(choice, &self.meant, self.now);
        self.meant = s.meant.clone();
        s
    }
    fn ids(&mut self) -> Vec<String> {
        ids(&self.look())
    }
    /// How many searches there were for everything, and for changes only.
    fn searches(&self) -> (usize, usize) {
        let all: Vec<Request> = self.server.requests().into_iter().filter(|r| r.path.ends_with("/issues/search") && r.value("owner").is_some()).collect();
        let changes = all.iter().filter(|r| r.value("since") == Some("2026-12-23T11:46:30Z")).count();
        (all.len() - changes, changes)
    }
    fn forget_requests(&self) {
        self.server.seen.lock().unwrap().clear();
    }
}
fn ids(s: &Snapshot) -> Vec<String> {
    let mut ids: Vec<String> = s.result.as_ref().unwrap().pulls.iter().map(|p| p.id()).collect();
    ids.sort();
    ids
}
fn waiting(pulls: Vec<serde_json::Value>) -> fake::Repo {
    fake::Repo { checks: check("pending"), ..repo(pulls) }
}
const TIME: Option<&str> = Some("Wed, 23 Dec 2026 12:01:30 GMT");

/// After a merge, all of them can be in doubt at once.
#[test]
fn waits_only_once_for_the_conflicts() {
    let mut in_doubt = pulls(1..=12);
    in_doubt.iter_mut().for_each(|p| p["mergeable"] = json!(false));
    let mut r = rig(fake::Gitea::new([("a/b", waiting(in_doubt))]));
    let delay = Duration::from_millis(500);
    r.gitea = Gitea::new(&format!("http://localhost:{}", r.server.port), "good", &Authorities::usual(), |_| None, delay).unwrap();
    let start = Instant::now();
    assert_eq!(r.ids().len(), 12);
    // With four at a time it would be three times as long.
    assert!(start.elapsed() >= delay && start.elapsed() < delay * 5 / 2, "{:?}", start.elapsed());
}

// MARK: Whose it is and what it may do

#[test]
fn names_the_account() {
    let mut r = rig(fake::Gitea::new([]));
    assert_eq!(r.gitea.check(), (Ok(Account { id: 5, name: "leo".into() }), None));
    let seen = r.server.requests();
    assert!(seen.len() == 1 && seen[0].method == "GET" && seen[0].path == "/api/v1/token" && seen[0].header("Authorization") == Some("token good"));
}

#[test]
fn exactly_these_scopes() {
    let (issue, repository) = ("read:issue", "read:repository");
    for (scopes, expected) in [
        (vec!["all"], AccessError::TooManyScopes),
        (vec!["write:repository", issue], AccessError::TooManyScopes),
        (vec![issue, repository, "read:user"], AccessError::TooManyScopes),
        (vec![issue, repository, "sudo"], AccessError::TooManyScopes),
        (vec!["public-only", "write:repository", issue], AccessError::TooManyScopes),
        (vec![issue, repository, "public-only"], AccessError::PublicOnly),
        (vec![repository], AccessError::MissingScopes),
        (vec![issue], AccessError::MissingScopes),
        (vec![], AccessError::MissingScopes),
    ] {
        let mut r = rig(fake::Gitea { scopes, ..fake::Gitea::new([("a/b", repo(pulls(1..=1)))]) });
        assert_eq!(r.gitea.check().0, Err(expected.clone().into()));
        // Without asking first it loads nothing with it either.
        assert_eq!(r.look().result.err(), Some(expected.into()));
        assert!(r.server.requests().iter().all(|r| r.path == "/api/v1/token"));
    }
}

#[test]
fn says_why_it_fails() {
    let failure = |token: Reply, version: Reply| {
        let s = answering(None, move |r| if r.path.ends_with("/token") { token.clone() } else { version.clone() });
        connected(&s, "").check().0.unwrap_err()
    };
    let none = || reply(404, "");
    assert_eq!(failure(reply(401, ""), none()), AccessError::Rejected.into());
    assert_eq!(failure(none(), reply(200, r#"{"version":"1.26.4"}"#)), AccessError::TooOld("1.26.4".into()).into());
    assert_eq!(failure(none(), none()), AccessError::NotGitea.into());
    assert_eq!(failure(none(), reply(200, "<html>")), AccessError::NotGitea.into());
    assert_eq!(failure(reply(200, "<html>"), none()), AccessError::NotGitea.into());
    assert_eq!(failure(reply(502, ""), none()), LoadError::Http(502).into());
    assert_eq!(failure(reply(302, ""), none()), LoadError::Http(302).into());
    // Without an id Gitea would return the repositories of the whole server.
    for user in [json!(null), json!({"id": 0, "login": "x"})] {
        let a = json!({"scopes": ["read:issue", "read:repository"], "user": user}).to_string();
        assert_eq!(failure(reply(200, a), none()), LoadError::Unreadable.into());
    }
}

#[test]
fn an_address_with_a_path() {
    let s = answering(None, |_| reply(401, ""));
    connected(&s, "/forge").check().0.unwrap_err();
    assert_eq!(s.requests()[0].path, "/forge/api/v1/token");
}

// MARK: One look

#[test]
fn loads_with_its_own_account() {
    let mut r = rig(fake::Gitea::new([("a/b", repo(pulls(1..=1))), ("c/d", repo(pulls(1..=1)))]));
    for _ in 0..2 {
        let s = r.look();
        assert!(ids(&s) == ["a/b#1", "c/d#1"] && s.pause.is_none());
    }
    // `fake::Gitea` checks for whom it asks, and answers nothing but GET.
    assert_eq!(r.server.count("/token"), 1);
}

#[test]
fn loads_hidden_ones_on_request() {
    let mut r = rig(fake::Gitea::new(["a/b", "c/d", "e/f"].map(|n| (n, repo(pulls(1..=1))))));
    let mut c = Choice::default();
    c.repo_levels.extend(["a/b", "c/d"].map(|n| (n.into(), RepoLevel::Hidden)));
    c.even_if_hidden.insert("a/b".into());
    assert_eq!(ids(&r.look_with(&c)), ["a/b#1", "e/f#1"]);
}

/// With ntfy someone types the names.
#[test]
fn hidden_however_it_is_spelled() {
    let mut r = rig(fake::Gitea::new(["Big/Quiet", "e/f"].map(|n| (n, repo(pulls(1..=1))))));
    let mut c = Choice::default();
    c.repo_levels.insert("big/quiet".into(), RepoLevel::Hidden);
    assert_eq!(ids(&r.look_with(&c)), ["e/f#1"]);
    // Not twice either.
    c.repo_levels.insert("big/quiet".into(), RepoLevel::All);
    assert_eq!(ids(&r.look_with(&c)), ["Big/Quiet#1", "e/f#1"]);
}

#[test]
fn labels_from_everywhere() {
    let labels = |l: &[&str]| Some(l.iter().map(|s| s.to_string()).collect());
    let mut own = pull(1);
    own["labels"] = json!([{"name": "organization"}]);
    let mut r = rig(fake::Gitea::new([
        ("a/b", fake::Repo { labels: labels(&["bug", "big"]), ..repo(vec![own]) }),
        ("a/c", fake::Repo { labels: labels(&["bug", "more"]), ..repo(vec![]) }),
        // Does not answer.
        ("a/d", repo(vec![])),
    ]));
    let o = r.look().result.unwrap();
    assert_eq!(r.gitea.labels(&o, r.now), BTreeSet::from(["big", "bug", "more", "organization"].map(String::from)));
}

#[test]
fn revoked() {
    let mut r = rig(fake::Gitea::new([("a/b", repo(vec![]))]));
    r.look().result.unwrap();
    r.change(|g| g.tokens.clear());
    for n in 1..=2 {
        let s = r.look();
        assert!(s.result.err() == Some(AccessError::Rejected.into()) && s.pause.is_none());
        // Next time it asks again whose token it is.
        assert_eq!(r.server.count("/token"), n);
    }
}

#[test]
fn scopes_changed_later() {
    let mut r = rig(fake::Gitea::new([("a/b", repo(pulls(1..=1)))]));
    r.look().result.unwrap();
    let missing = r#"{"message":"token does not have at least one of required scope(s), required=[read:issue], token scope=read:repository"}"#;
    r.change(|g| {
        g.scopes.pop();
        g.repo("a/b").broken = vec![("/pulls", reply(403, missing))];
    });
    assert_eq!(r.look().result.err(), Some(AccessError::MissingScopes.into()));
}

// MARK: The server needs a break

#[test]
fn asks_nothing_after_429() {
    let mut r = rig(fake::Gitea::new([("a/b", repo(pulls(1..=30)))]));
    r.change(|g| g.repo("a/b").broken = vec![("/status", reply(429, "").with("Retry-After", 120))]);
    let s = r.look();
    assert_eq!(s.pause, Some(Pause { after: Some(120) }));
    // What was already on its way still arrives, then it stops.
    assert!(r.server.count("/status") < 30 && s.result.is_err());
    // The next look may ask again.
    r.change(|g| g.repo("a/b").broken.clear());
    assert_eq!(r.ids().len(), 30);
}

#[test]
fn overloaded_but_partly_loaded() {
    let mut r = rig(fake::Gitea::new([("a/b", repo(pulls(1..=2)))]));
    r.change(|g| g.repo("a/b").broken = vec![("/s1/status", reply(503, ""))]);
    let s = r.look();
    assert!(ids(&s) == ["a/b#2"] && s.pause == Some(Pause { after: None }));
}

/// Otherwise a single broken pull request would slow everything down for good.
#[test]
fn one_broken_pull_does_not_slow_down() {
    let mut r = rig(fake::Gitea::new([("a/b", repo(pulls(1..=2)))]));
    r.change(|g| g.repo("a/b").broken = vec![("/s1/status", reply(500, ""))]);
    let s = r.look();
    assert!(s.result.unwrap().not_loaded == BTreeSet::from(["a/b#1".into()]) && s.pause.is_none());
}

#[test]
fn nothing_arrives() {
    // While verifying, and only after that.
    for from_the_start in [true, false] {
        for status in [500, 502, 0] {
            let mut r = rig(fake::Gitea::new([("a/b", repo(vec![]))]));
            if !from_the_start {
                r.gitea.check().0.unwrap();
            }
            r.change(|g| g.down = Some(reply(status, "")));
            let s = r.look();
            assert_eq!(s.pause, Some(Pause { after: None }));
            let is_expected = match s.result {
                Err(GiteaError::Load(LoadError::Http(code))) => code == status,
                Err(GiteaError::Load(LoadError::Network(Failure::Unreachable(_)))) => status == 0,
                _ => false,
            };
            assert!(is_expected, "{status}");
        }
    }
}

// MARK: Loading only what changed

#[test]
fn loads_unchanged_only_once() {
    // Without a target branch in the answers it cannot tell whether that one moved.
    let mut p = pull(1);
    p["base"]["sha"] = json!("m1");
    let mut r = rig(fake::Gitea { time: TIME, ..fake::Gitea::new([("a/b", waiting(vec![p]))]) });
    let branch = json!({"protected": true, "required_approvals": 0, "enable_status_check": true, "user_can_merge": true, "commit": {"id": "m1"}}).to_string();
    r.change(|g| g.repo("a/b").broken = vec![("/branches/main", reply(200, branch))]);
    // The second time as well, because Gitea might still have been checking for conflicts.
    for _ in 0..2 {
        assert_eq!(r.ids(), ["a/b#1"]);
    }
    assert_eq!(r.server.count("/a/b/pulls"), 2);
    r.forget_requests();
    for _ in 0..3 {
        assert_eq!(r.ids(), ["a/b#1"]);
    }
    let count = |end| r.server.count(end);
    assert_eq!((count("/a/b/pulls"), count("/repos/search"), count("/branches/main"), count("/status"), count("/branch_protections")), (0, 0, 3, 3, 0));
    assert_eq!(r.searches(), (0, 3));
    // Too old: everything.
    r.forget_requests();
    r.now = r.now + 1800.0;
    assert_eq!(r.ids(), ["a/b#1"]);
    let count = |end| r.server.count(end);
    assert_eq!((count("/a/b/pulls"), count("/repos/search"), count("/branch_protections")), (1, 1, 1));
    assert_eq!(r.searches(), (1, 0));
}

/// Without the server's clock there is no safe point to search from.
#[test]
fn loads_everything_without_a_clock() {
    let mut r = rig(fake::Gitea::new([("a/b", waiting(pulls(1..=1)))]));
    for _ in 0..3 {
        assert_eq!(r.ids(), ["a/b#1"]);
    }
    assert_eq!(r.searches(), (3, 0));
}

/// Whatever is missing could have been renamed. Then nothing from before counts.
#[test]
fn starts_over_after_a_failure() {
    let mut r = rig(fake::Gitea { time: TIME, ..fake::Gitea::new([("a/b", waiting(pulls(1..=2)))]) });
    for _ in 0..3 {
        assert_eq!(r.ids().len(), 2);
    }
    r.change(|g| g.repo("a/b").broken = vec![("/s1/status", reply(500, ""))]);
    assert_eq!(r.ids(), ["a/b#2"]);
    r.change(|g| g.repo("a/b").broken.clear());
    r.forget_requests();
    assert_eq!(r.ids().len(), 2);
    assert_eq!((r.server.count("/repos/search"), r.server.count("/a/b/pulls"), r.searches()), (1, 1, (1, 0)));
}
