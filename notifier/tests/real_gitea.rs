//! What only a real Gitea can show: what it counts as a change, what a token may do, and whether loading only what changed finds the same as loading everything.
//!
//! Needs a Gitea to start: `LGTM_GITEA=/usr/local/bin/gitea cargo test --test real_gitea -- --ignored`. The image for the tests has one, see README.md.

#[path = "common/throwaway_gitea.rs"]
mod throwaway_gitea;

use lgtm_notifier::{
    authorities::Authorities,
    date::Date,
    gitea::{AccessError, Gitea, GiteaError, encoded_path},
    http::Client,
    kept::{Kept, OVERLAP},
    memory::NotificationState,
    renamed::Meant,
    rules::{
        loading::{LoadError, Look, Reply, Source},
        notifying::Overview,
        pull::Step,
    },
    settings::{Choice, RepoLevel},
    state::{Catalog, CatalogEntry},
};
use serde_json::{Value, json};
use std::{
    sync::atomic::{AtomicUsize, Ordering},
    thread::sleep,
    time::Duration,
};
use throwaway_gitea::{ThrowawayGitea, eventually};

impl ThrowawayGitea {
    fn access(&self, token: &str) -> Gitea {
        Gitea::new(&self.base, token, &Authorities::usual(), |_| None, Duration::from_millis(300)).unwrap()
    }
}

const EXACT: [&str; 2] = ["read:repository", "read:issue"];

/// From the first look until "ready", with a token created by someone without admin rights.
#[test]
#[ignore = "needs a real Gitea"]
fn from_the_token_to_ready() {
    let g = ThrowawayGitea::start("token");
    let refused = |n: &str, scopes: &[&str]| g.access(&g.token(n, scopes)).check().0.expect_err("refused");
    assert_eq!(refused("1", &["all"]), AccessError::TooManyScopes.into());
    assert_eq!(refused("2", &["write:repository", "read:issue"]), AccessError::TooManyScopes.into());
    assert_eq!(refused("3", &["read:repository", "read:issue", "read:user"]), AccessError::TooManyScopes.into());
    assert_eq!(refused("4", &["read:repository"]), AccessError::MissingScopes.into());
    assert_eq!(refused("5", &["read:repository", "read:issue", "public-only"]), AccessError::PublicOnly.into());
    assert_eq!(g.access("wrong").check().0, Err::<_, GiteaError>(AccessError::Rejected.into()));

    let mut a = g.access(&g.token("6", &EXACT));
    assert_eq!(a.check().0.unwrap().name, "leo");
    let catalog = Catalog { reasons: vec![CatalogEntry { key: "ready".into(), name: String::new(), on_by_default: true }], labels: vec![] };
    let (mut state, mut now, mut sha) = (NotificationState::default(), Date::now(), String::new());
    let mut look = || {
        now = now + 60.0;
        let o = a.snapshot(&Choice::default(), &Meant::default(), now).result.unwrap();
        assert!(o.not_loaded.is_empty() && o.pulls.len() == 1 && !o.pulls[0].protection_unknown());
        sha.clone_from(&o.pulls[0].pr.head.sha);
        let due = state.compare(&o, &Choice::default(), &catalog, now).due;
        due.iter().for_each(|d| state.accepted(d));
        (due.len(), o.pulls[0].step(), o.pulls[0].is_ready(), sha.clone())
    };
    let (due, step, is_ready, sha) = look();
    assert_eq!((due, step, is_ready), (0, None, false));
    g.perform("POST", &format!("repos/dom/a/statuses/{sha}"), json!({"context": "ci", "state": "success"}));
    assert_eq!(look().0, 1);
    assert_eq!(look().0, 0);
}

/// Like the notifier's connection, but it counts how often someone asks for the list of pull requests.
struct Counting<'a> {
    client: &'a Client,
    authorization: String,
    lists: AtomicUsize,
}
impl Source for Counting<'_> {
    fn get(&self, path: &str, query: &[(&str, &str)]) -> Result<Reply, LoadError> {
        if path == "dom/a/pulls" {
            self.lists.fetch_add(1, Ordering::Relaxed);
        }
        let query: Vec<String> = query.iter().map(|(k, v)| format!("{k}={v}")).collect();
        let a = self.client.get(&format!("/api/v1/repos/{}?{}", encoded_path(path), query.join("&")), &[("Authorization", &self.authorization)]).map_err(LoadError::Network)?;
        if a.status != 200 {
            return Err(LoadError::Http(a.status));
        }
        // The search begins some time before the last look. Without that, only what Gitea itself counts as a change is found, and nobody has to wait here.
        let time = a.header("Date").and_then(Date::read_http).map(|t| t + OVERLAP);
        Ok(Reply { total: a.header("X-Total-Count").and_then(|h| h.parse().ok()), time, body: a.body })
    }
    fn wait(&self) {
        sleep(Duration::from_millis(300));
    }
}

struct Comparison<'a> {
    gitea: &'a ThrowawayGitea,
    source: Counting<'a>,
    account: i64,
    kept: Kept,
    /// How far the notifier's clock is ahead.
    ahead: f64,
}
impl Comparison<'_> {
    fn look(&self, kept: &Kept) -> Vec<String> {
        let o: Overview = Look { source: &self.source, kept, account: self.account, now: Date::now() + self.ahead }.load(&Choice::default()).unwrap();
        assert!(o.not_loaded.is_empty(), "{:?}", o.not_loaded);
        let mut all: Vec<String> = o
            .pulls
            .iter()
            .map(|p| {
                let (labels, button): (Vec<&str>, (Option<Step>, bool, bool)) = (p.pr.labels().collect(), (p.step(), p.is_ready(), p.is_outdated()));
                format!("{} {} {labels:?} {} {} {:?} {:?} {button:?} {}", p.id(), p.pr.title, p.pr.head.sha, p.pr.base.branch, p.pr.draft, p.pr.mergeable, p.is_red())
            })
            .collect();
        all.sort();
        all
    }
    /// The list has to come from last time, otherwise all of this proves nothing.
    fn keeps_the_list(&self) -> bool {
        self.source.lists.store(0, Ordering::Relaxed);
        self.look(&self.kept);
        self.source.lists.load(Ordering::Relaxed) == 0
    }
    /// One look after the change has to be enough.
    fn after(&self, what: &str, change: impl FnOnce(&ThrowawayGitea)) {
        assert!(eventually(40, || self.keeps_the_list()), "before: {what}");
        // Gitea notes changes to the second.
        sleep(Duration::from_millis(1100));
        let before = self.look(&self.kept);
        change(self.gitea);
        // Gitea checks for conflicts in the background. What it says until then differs from one moment to the next.
        let (mut expected, mut found) = (vec![], vec![]);
        eventually(40, || {
            (expected, found) = (self.look(&Kept::default()), self.look(&self.kept));
            found != before && expected == found
        });
        assert_eq!(found, expected, "after: {what}");
        assert_ne!(found, before, "changed: {what}");
        println!("{what}: same");
    }
}

#[test]
#[ignore = "needs a real Gitea"]
fn loading_what_changed_finds_everything() {
    let g = ThrowawayGitea::start("changes");
    let token = g.token("t", &EXACT);
    let account = g.access(&token).check().0.unwrap().id;
    let source = Counting { client: &g.client, authorization: format!("token {token}"), lists: AtomicUsize::new(0) };
    let mut c = Comparison { gitea: &g, source, account, kept: Kept::default(), ahead: 0.0 };
    let repo = "repos/dom/a";
    let sha = g.perform("GET", &format!("{repo}/pulls/1"), Value::Null)["head"]["sha"].as_str().unwrap().to_owned();
    let status = |state: &'static str| {
        let sha = &sha;
        move |g: &ThrowawayGitea| drop(g.perform("POST", &format!("{repo}/statuses/{sha}"), json!({"context": "ci", "state": state})))
    };
    let edit = |n: usize, body: Value| move |g: &ThrowawayGitea| drop(g.perform("PATCH", &format!("{repo}/pulls/{n}"), body));
    let review = |event: &'static str| move |g: &ThrowawayGitea| drop(g.perform_as("mia", "POST", &format!("{repo}/pulls/1/reviews"), json!({"event": event, "body": "x"})));

    c.after("red", status("failure"));
    c.after("green", status("success"));
    c.after("approval needed", |g| drop(g.perform("PATCH", &format!("{repo}/branch_protections/main"), json!({"required_approvals": 1, "block_on_rejected_reviews": true}))));
    c.after("approved", review("APPROVED"));
    c.after("changes requested", review("REQUEST_CHANGES"));
    c.after("approved again", review("APPROVED"));
    c.after("title", edit(1, json!({"title": "WIP: x"})));
    c.after("no longer a draft", edit(1, json!({"title": "feat: y"})));
    let label = g.perform("POST", &format!("{repo}/labels"), json!({"name": "later", "color": "#00aabb"}))["id"].clone();
    c.after("label", |g| drop(g.perform("POST", &format!("{repo}/issues/1/labels"), json!({"labels": [label]}))));
    c.after("label removed", |g| drop(g.perform("DELETE", &format!("{repo}/issues/1/labels/{label}"), Value::Null)));
    g.perform("PATCH", &format!("{repo}/branch_protections/main"), json!({"block_on_outdated_branch": true, "enable_push": true}));
    // Only whoever administers the repository may read this rule.
    let role = |permission: &str| drop(g.perform("PUT", &format!("{repo}/collaborators/leo"), json!({"permission": permission})));
    role("admin");
    let is_ready = || c.look(&c.kept)[0].contains("(Some(Merge), true, false)");
    assert!(eventually(40, is_ready), "{:?}", c.look(&c.kept));
    c.after("outdated", |g| drop(g.perform("POST", &format!("{repo}/contents/y.txt"), json!({"content": "eQ==", "message": "y", "branch": "main"}))));
    assert!(c.look(&c.kept)[0].contains("(None, false, true)"), "{:?}", c.look(&c.kept));
    // Asked right away, Gitea still says the old merge_base. It must not be kept.
    c.after("updated", |g| {
        assert!(eventually(40, || g.ask("dom", "POST", &format!("{repo}/pulls/1/update?style=merge"), Value::Null).0 == 200));
        let sha = g.perform("GET", &format!("{repo}/pulls/1"), Value::Null)["head"]["sha"].as_str().unwrap().to_owned();
        g.perform("POST", &format!("{repo}/statuses/{sha}"), json!({"context": "ci", "state": "success"}));
    });
    assert!(eventually(40, is_ready), "{:?}", c.look(&c.kept));
    role("write");
    c.after("push", |g| drop(g.perform("POST", &format!("{repo}/contents/z.txt"), json!({"content": "eg==", "message": "z", "branch": "b"}))));
    g.perform("POST", &format!("{repo}/contents/x.txt"), json!({"content": "b3RoZXI=", "message": "x", "branch": "main", "new_branch": "c"}));
    c.after("second pull request", |g| drop(g.perform("POST", &format!("{repo}/pulls"), json!({"title": "fix: x", "head": "c", "base": "main"}))));
    c.after("closed", edit(1, json!({"state": "closed"})));
    c.after("reopened", edit(1, json!({"state": "open"})));
    g.perform("POST", &format!("{repo}/branches"), json!({"new_branch_name": "old", "old_branch_name": "main"}));
    c.after("another target", edit(2, json!({"base": "old"})));
    c.after("back again", edit(2, json!({"base": "main"})));
    // It hears of new rules only after ten minutes, unless something looks ready.
    g.perform("DELETE", &format!("{repo}/branch_protections/main"), Value::Null);
    c.ahead += 601.0;
    // Nothing happens on a pull request here, only on the target branch.
    c.after("conflict", |g| drop(g.perform("POST", &format!("{repo}/contents/x.txt"), json!({"content": "bWFpbg==", "message": "x", "branch": "main"}))));
    let file = g.perform("GET", &format!("{repo}/contents/x.txt"), Value::Null)["sha"].clone();
    c.after("conflict solved", |g| drop(g.perform("DELETE", &format!("{repo}/contents/x.txt"), json!({"sha": file, "message": "x", "branch": "main"}))));
    c.after("merged", |g| {
        // After a push it briefly puts everyone off.
        assert!(eventually(40, || g.ask("dom", "POST", &format!("{repo}/pulls/2/merge"), json!({"Do": "merge"})).0 == 200));
    });
    // One that is not in the list yet.
    c.after("new repository", |g| {
        g.perform("POST", "user/repos", json!({"name": "n", "auto_init": true, "private": true, "default_branch": "main"}));
        g.perform("PUT", "repos/dom/n/collaborators/leo", json!({"permission": "write"}));
        g.perform("POST", "repos/dom/n/contents/x.txt", json!({"content": "eA==", "message": "x", "branch": "main", "new_branch": "b"}));
        g.perform("POST", "repos/dom/n/pulls", json!({"title": "feat: n", "head": "b", "base": "main"}));
    });
}

/// The answers say the number of each repository, and it stays when someone renames one.
#[test]
#[ignore = "needs a real Gitea"]
fn hidden_under_a_new_name() {
    let g = ThrowawayGitea::start("renamed");
    let mut a = g.access(&g.token("r", &EXACT));
    // Something that concerns leo, so that it shows up in the search even while the repository is hidden.
    g.perform_as("leo", "POST", "repos/dom/a/contents/l.txt", json!({"content": "bA==", "message": "l", "branch": "main", "new_branch": "l"}));
    g.perform_as("leo", "POST", "repos/dom/a/pulls", json!({"title": "feat: l", "head": "l", "base": "main"}));
    let choice = Choice { repo_levels: [("dom/a".into(), RepoLevel::Hidden)].into(), ..Choice::default() };
    let (mut meant, now) = (Meant::default(), Date::now());
    let mut look = |choice: &Choice| {
        let s = a.snapshot(choice, &meant, now);
        meant = s.meant;
        let mut ids: Vec<String> = s.result.unwrap().pulls.iter().map(|p| p.id()).collect();
        ids.sort();
        (s.choice.repo_levels.into_keys().collect::<Vec<_>>(), ids)
    };
    let name = |name: &str| Some(name.to_owned());
    assert_eq!(look(&choice), (Vec::from_iter(name("dom/a")), vec![]));
    for (old, new) in [("a", "z"), ("z", "Z")] {
        g.perform("PATCH", &format!("repos/dom/{old}"), json!({"name": new}));
        // The clock stands still, so it cannot be because the list got too old.
        assert_eq!(look(&choice), (Vec::from_iter(name(&format!("dom/{new}"))), vec![]));
    }
    // A new one under the old name is not hidden.
    g.perform("POST", "user/repos", json!({"name": "a", "auto_init": true, "private": true, "default_branch": "main"}));
    g.perform("PUT", "repos/dom/a/collaborators/leo", json!({"permission": "write"}));
    g.perform_as("leo", "POST", "repos/dom/a/contents/x.txt", json!({"content": "eA==", "message": "x", "branch": "main", "new_branch": "b"}));
    g.perform_as("leo", "POST", "repos/dom/a/pulls", json!({"title": "feat: x", "head": "b", "base": "main"}));
    assert_eq!(look(&choice).1, ["dom/a#1"]);
}
