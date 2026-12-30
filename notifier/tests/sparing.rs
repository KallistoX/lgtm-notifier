//! The notifier only loads what may have changed since the last look. The app loads everything every time. Here a made-up Gitea goes through random changes,
//! and after each of them both ways have to arrive at the same.
//!
//! One seed is one run. Before a new version there are more of them: `SPARING_RUNS=400`. A run that fails names its seed: `SPARING_SEED=17 cargo test --test sparing`.

use lgtm_notifier::{
    date::Date,
    kept::Kept,
    rules::{
        loading::{LoadError, Look, Reply, Source},
        notifying::Overview,
        pull::Step,
    },
    settings::{Choice, RepoLevel},
};
use serde_json::{Value, json};
use std::{
    collections::{BTreeMap, BTreeSet},
    env,
    sync::atomic::{AtomicUsize, Ordering},
    thread,
};

struct Dice(u64);
impl Dice {
    fn below(&mut self, n: usize) -> usize {
        // SplitMix64
        self.0 = self.0.wrapping_add(0x9E37_79B9_7F4A_7C15);
        let mut z = self.0;
        z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
        ((z ^ (z >> 31)) % n as u64) as usize
    }
    fn one_in(&mut self, n: usize) -> bool {
        self.below(n) == 0
    }
}

struct Pull {
    head: usize,
    base: &'static str,
    has_conflict: bool,
    /// What the list said before the last change. Gitea checks for conflicts only afterwards, so one list may still say the old one.
    had_conflict: bool,
    /// The commit of the target branch it has, and what the list said before the last change. Gitea finds this out in the same way.
    merge_base: usize,
    had_merge_base: usize,
    /// From this look on it shows the new result.
    checked_at: usize,
    updated: f64,
    is_open: bool,
    is_draft: bool,
    concerns: bool,
    is_approved: bool,
}
#[derive(Clone, Copy, PartialEq)]
struct Rule {
    needs_more: bool,
    approvals: i64,
    up_to_date: bool,
}
struct Repo {
    name: &'static str,
    may_merge: bool,
    pulls: Vec<Pull>,
    /// The latest commit of both target branches.
    branches: BTreeMap<&'static str, usize>,
    rule: Rule,
    /// By the clock of the notifier. No search tells about these.
    rule_changed: f64,
    changed: f64,
}
struct World {
    repos: Vec<Repo>,
    /// By commit: the required check, and one that is not required.
    checks: BTreeMap<usize, [&'static str; 2]>,
    commits: usize,
    now: f64,
    look: usize,
    /// The server's clock is different.
    offset: f64,
    /// And the clock of the proxy in front of it is ahead of that. The answers carry this one.
    ahead: f64,
    requests: AtomicUsize,
}

const BRANCHES: [&str; 2] = ["main", "release/1"];
/// A commit that is no longer the latest one of any branch.
const OLDER: usize = 0;
const REPOS: [&str; 5] = ["a/one", "a/two", "b/three", "b/four", "c/five"];

impl World {
    fn repo(&mut self, d: &mut Dice) {
        let Some(name) = REPOS.get(self.repos.len()) else { return };
        let branches = BRANCHES.map(|b| (b, self.commit())).into();
        let (rule, may_merge) = (Rule { needs_more: d.one_in(4), approvals: d.below(2) as i64, up_to_date: d.one_in(2) }, !d.one_in(4));
        self.repos.push(Repo { name, may_merge, pulls: vec![], branches, rule, rule_changed: self.now, changed: self.now });
    }
    fn commit(&mut self) -> usize {
        self.commits += 1;
        self.commits
    }
    fn open(&mut self, d: &mut Dice) {
        let head = self.commit();
        self.checks.insert(head, [["pending", "success", "failure"][d.below(3)], ["success", "success", "pending", "failure"][d.below(4)]]);
        let (now, has_conflict, i, base) = (self.now, d.one_in(4), d.below(self.repos.len()), BRANCHES[usize::from(d.one_in(4))]);
        let p = Pull {
            head,
            base,
            merge_base: self.repos[i].common(base, d),
            had_merge_base: OLDER,
            has_conflict,
            had_conflict: d.one_in(2),
            checked_at: self.look + d.below(3),
            updated: now,
            is_open: true,
            is_draft: d.one_in(6),
            concerns: d.one_in(3),
            is_approved: d.one_in(2),
        };
        self.repos[i].pulls.push(p);
    }

    /// Something that happens in Gitea.
    fn change(&mut self, d: &mut Dice) {
        let (now, look, r) = (self.now, self.look, d.below(self.repos.len()));
        let what = d.below(20);
        match what {
            0 | 1 => return self.open(d),
            2 if d.one_in(4) => return self.repo(d),
            3 if d.one_in(3) => {
                let r = &mut self.repos[r];
                r.rule = Rule { needs_more: d.one_in(3), approvals: d.below(2) as i64, up_to_date: d.one_in(2) };
                r.rule_changed = now;
                return;
            }
            // Someone pushes to the target branch. Afterwards there may be a conflict, or no longer one. No pull request counts as changed.
            4..=6 => {
                let (commit, b) = (self.commit(), BRANCHES[d.below(2)]);
                let r = &mut self.repos[r];
                r.branches.insert(b, commit);
                for p in r.pulls.iter_mut().filter(|p| p.base == b) {
                    p.checked(d, look);
                }
                return;
            }
            _ => {}
        }
        let head = self.commit();
        let repo = &mut self.repos[r];
        let n = d.below(repo.pulls.len().max(1));
        let common = BRANCHES.map(|b| repo.common(b, d));
        let Some(p) = repo.pulls.get_mut(n) else { return };
        match what {
            7 | 8 => {
                self.checks.insert(head, ["pending"; 2]);
                p.head = head;
                p.checked(d, look);
                // Mostly someone updates it.
                p.merge_base = if d.one_in(3) { p.merge_base } else { common[usize::from(p.base != BRANCHES[0])] };
                p.updated = now;
            }
            9 => (p.is_open, p.updated) = (!p.is_open, now),
            10 => (p.is_draft, p.updated) = (!p.is_draft, now),
            11 => {
                let b = d.below(2);
                p.base = BRANCHES[b];
                p.checked(d, look);
                p.merge_base = common[b];
                p.updated = now;
            }
            // None of these counts as a change here.
            12 => p.concerns = !p.concerns,
            13 | 14 => p.is_approved = !p.is_approved,
            _ => {
                self.checks.get_mut(&p.head).unwrap()[usize::from(d.one_in(3))] = ["success", "success", "failure", "pending"][d.below(4)];
            }
        }
    }
}
impl Pull {
    fn checked(&mut self, d: &mut Dice, look: usize) {
        (self.had_conflict, self.had_merge_base) = self.shows(look);
        self.has_conflict = d.one_in(3);
        // The next look is the first one after the change.
        self.checked_at = look + d.below(3);
    }
    fn shows(&self, look: usize) -> (bool, usize) {
        if look < self.checked_at { (self.had_conflict, self.had_merge_base) } else { (self.has_conflict, self.merge_base) }
    }
}
impl Repo {
    /// The latest commit of the target branch, or an older one.
    fn common(&self, branch: &str, d: &mut Dice) -> usize {
        if d.one_in(3) { OLDER } else { self.branches[branch] }
    }
    fn json(&self, i: usize, look: usize) -> Value {
        let (p, (conflict, merge_base)) = (&self.pulls[i], self.pulls[i].shows(look));
        json!({"number": i + 1, "title": "t", "created_at": "2026-12-20T10:00:00Z", "updated_at": "2026-12-20T10:00:00Z", "mergeable": !conflict, "merge_base": format!("c{merge_base}"),
            "draft": p.is_draft, "state": if p.is_open { "open" } else { "closed" }, "user": {"login": "x"}, "html_url": "https://git.test/x",
            "head": {"sha": format!("c{}", p.head), "ref": "topic"}, "base": {"ref": p.base, "sha": format!("c{}", self.branches[p.base])}})
    }
}

impl Source for World {
    fn get(&self, path: &str, query: &[(&str, &str)]) -> Result<Reply, LoadError> {
        self.requests.fetch_add(1, Ordering::Relaxed);
        let value = |n: &str| query.iter().find(|(k, _)| *k == n).map(|(_, v)| *v);
        let list = |all: Vec<Value>| -> (Value, Option<usize>) {
            let (page, limit) = (value("page").unwrap().parse::<usize>().unwrap(), 3);
            let n = all.len();
            (all.into_iter().skip((page - 1) * limit).take(limit).collect(), Some(n))
        };
        let (body, total) = if path == "search" {
            let (l, n) =
                list(self.repos.iter().enumerate().map(|(i, r)| json!({"id": i + 1, "full_name": r.name, "permissions": {"admin": false, "push": r.may_merge}})).collect());
            (json!({"data": l}), n)
        } else if path == "issues/search" {
            let since = value("since").map(|s| Date::read(s).unwrap().0 - self.offset);
            let mut hits = vec![];
            for (i, r) in self.repos.iter().enumerate().filter(|(_, r)| value("owner").is_none_or(|o| r.name.starts_with(&format!("{o}/")))) {
                for (n, p) in r.pulls.iter().enumerate() {
                    let is_wanted = match (since, value("owner")) {
                        (Some(s), _) => p.updated >= s,
                        (None, Some(_)) => p.is_open,
                        (None, None) => p.is_open && p.concerns && value("created").is_some(),
                    };
                    if is_wanted {
                        let state = if p.is_open { "open" } else { "closed" };
                        hits.push(
                            json!({"id": i * 1000 + n, "number": n + 1, "state": state, "repository": {"full_name": r.name}, "updated_at": Date(p.updated + self.offset).text()}),
                        );
                    }
                }
            }
            list(hits)
        } else {
            let r = self.repos.iter().find(|r| path.starts_with(&format!("{}/", r.name))).unwrap();
            let pull = |n: &str| n.parse::<usize>().unwrap() - 1;
            match path[r.name.len() + 1..].split('/').collect::<Vec<_>>()[..] {
                ["pulls"] => list((0..r.pulls.len()).filter(|i| r.pulls[*i].is_open).map(|i| r.json(i, self.look)).collect()),
                ["pulls", n] => (r.json(pull(n), self.look), None),
                ["pulls", n, "reviews"] => list(if r.pulls[pull(n)].is_approved { vec![json!({"id": 1, "state": "APPROVED", "official": true})] } else { vec![] }),
                ["commits", c, "status"] => {
                    let [ci, lint] = self.checks[&c[1..].parse().unwrap()];
                    let (l, n) = list(vec![json!({"id": 1, "context": "ci", "status": ci}), json!({"id": 2, "context": "lint", "status": lint})]);
                    (json!({"statuses": l}), n)
                }
                ["branch_protections"] => {
                    let checks = if r.rule.needs_more { json!(["ci", "more"]) } else { json!(["ci"]) };
                    (
                        json!([{"rule_name": "**", "enable_status_check": true, "status_check_contexts": checks, "required_approvals": r.rule.approvals, "block_on_outdated_branch": r.rule.up_to_date}]),
                        None,
                    )
                }
                ["branches", ..] => {
                    let name = path.split_once("/branches/").unwrap().1;
                    let id = format!("c{}", r.branches[name]);
                    (json!({"protected": true, "required_approvals": 0, "enable_status_check": true, "user_can_merge": true, "commit": {"id": id}}), None)
                }
                _ => panic!("{path}"),
            }
        };
        Ok(Reply { body: serde_json::to_vec(&body).unwrap(), total, time: Some(Date((self.now + self.offset + self.ahead).floor())) })
    }
    fn wait(&self) {}
}

type Seen = BTreeMap<String, (String, bool, Option<Step>, String)>;
fn seen(o: &Overview) -> Seen {
    o.pulls
        .iter()
        .map(|p| (p.id(), (p.pr.head.sha.clone(), p.is_ready(), p.step(), format!("{:?} {:?} {}", p.pr.draft, p.pr.mergeable.filter(|_| p.pr.draft != Some(true)), p.is_red()))))
        .collect()
}

/// How many requests both ways made, and how often a pull request was outdated.
fn run(seed: u64) -> [usize; 3] {
    let mut d = Dice(seed);
    let mut w = World {
        repos: vec![],
        checks: BTreeMap::new(),
        commits: 0,
        now: 1000.5,
        look: 0,
        offset: d.below(7200) as f64 - 3600.0,
        ahead: [0, 0, 60, 800][d.below(4)] as f64,
        requests: AtomicUsize::new(0),
    };
    for _ in 0..1 + d.below(3) {
        w.repo(&mut d);
    }
    for _ in 0..d.below(12) {
        w.open(&mut d);
    }
    let (mut choice, kept) = (Choice::default(), Kept::default());
    let (mut sparing, mut full, mut compared, mut outdated) = (0, 0, 0, 0);
    for look in 1..=60 {
        if d.one_in(20) {
            let level = [RepoLevel::All, RepoLevel::Mine, RepoLevel::Hidden][d.below(3)];
            choice.repo_levels.insert(REPOS[d.below(REPOS.len())].into(), level);
        }
        // Mostly nothing happens.
        if d.one_in(3) {
            for _ in 0..1 + d.below(3) {
                w.now += d.below(20) as f64;
                w.change(&mut d);
            }
        }
        w.now += [15.0, 60.0, 60.0, 60.0, 400.0][d.below(5)] + d.below(100) as f64 / 100.0;
        w.look = look;

        let ask = |kept: &Kept| {
            w.requests.store(0, Ordering::Relaxed);
            let o = Look { source: &w, kept, account: 7, now: Date(w.now) }.load(&choice).unwrap();
            assert!(o.not_loaded.is_empty());
            (o, w.requests.load(Ordering::Relaxed))
        };
        let ((a, n), (b, m)) = (ask(&kept), ask(&Kept::default()));
        sparing += n;
        full += m;
        outdated += b.pulls.iter().filter(|p| p.is_outdated()).count();

        let context = || format!("seed {seed}, look {look}");
        // It may hear of a new repository only after ten minutes, and of a new rule as well.
        let stale = |at: f64| w.now - at <= 600.0;
        let (ours, theirs) = (seen(&a), seen(&b));
        if !w.repos.iter().any(|r| stale(r.changed)) {
            assert_eq!(ours.keys().collect::<Vec<_>>(), theirs.keys().collect::<Vec<_>>(), "{}", context());
            assert_eq!((&a.left_out, &a.closed), (&b.left_out, &b.closed), "{}", context());
            assert_eq!((&a.complete_repos, &a.mergeable_repos), (&b.complete_repos, &b.mergeable_repos), "{}", context());
            compared += 1;
        }
        let with_new_rule: BTreeSet<&str> = w.repos.iter().filter(|r| stale(r.rule_changed)).map(|r| r.name).collect();
        for (id, p) in &ours {
            let is_new = with_new_rule.contains(id.split('#').next().unwrap());
            // With an old rule it may say too late that something is ready, but never that it is ready when it is not.
            if !is_new || p.1 {
                assert_eq!(p, &theirs[id], "{}, {id}", context());
            }
        }
    }
    // Most looks have to be compared in full.
    assert!(compared > 0, "seed {seed}");
    [sparing, full, outdated]
}

#[test]
fn arrives_at_the_same_as_loading_everything() {
    if let Ok(seed) = env::var("SPARING_SEED") {
        run(seed.parse().unwrap());
        return;
    }
    let runs = env::var("SPARING_RUNS").map_or(100, |n| n.parse().unwrap());
    let all = [const { AtomicUsize::new(0) }; 3];
    thread::scope(|s| {
        for t in 0..4 {
            let all = &all;
            s.spawn(move || {
                for seed in (t..runs).step_by(4) {
                    for (sum, n) in all.iter().zip(run(seed)) {
                        sum.fetch_add(n, Ordering::Relaxed);
                    }
                }
            });
        }
    });
    let [sparing, full, outdated] = all.map(AtomicUsize::into_inner);
    println!("{sparing} requests instead of {full}, {outdated} times outdated");
    assert!(outdated > runs as usize, "hardly any pull request is outdated");
    assert!(sparing * 10 < full * 9, "{sparing} of {full}: it does not spare anything");
}
