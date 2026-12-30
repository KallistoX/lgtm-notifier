//! What stays from one look at Gitea to the next, so that it is not loaded again every minute.
//!
//! Two things tell that something changed: Gitea's search for pull requests updated since the last look, and the latest commit of the target branch.
//! Neither notices checks and reviews. Those are not kept here but read every time. After half an hour everything is loaded again anyway.

use crate::{
    date::Date,
    rules::answers::{BranchProtection, Hit, PullRequest, RepoInfo},
};
use std::{
    collections::{BTreeMap, BTreeSet, HashMap, HashSet},
    sync::{Mutex, MutexGuard},
};

/// How old something may be, in seconds.
const EVERYTHING: f64 = 1800.0;
/// No search tells about changes to these two.
const RULES: f64 = 600.0;
const REPOS: f64 = 600.0;
/// So long before the last look the search for changes starts. The time comes from the header of an answer. A proxy writes its own into it, which can be
/// ahead of the one Gitea gives to a pull request, and Gitea adds a new one to its search only a while later. Whatever falls into the gap would not show up
/// before everything is loaded again. Until a change is older than this, the list of its repository is loaded every time.
pub const OVERLAP: f64 = 900.0;

/// The rule for each target branch. Missing: it could not be read.
pub type Rules = BTreeMap<String, BranchProtection>;
/// Target branches with their latest commit.
pub type Targets = Vec<(String, String)>;

struct Owner {
    loaded: Date,
    asked: Date,
    hits: Vec<Hit>,
}

struct List {
    loaded: Date,
    pulls: Vec<PullRequest>,
    /// Gitea checks for conflicts only after a change. Until it was loaded twice with nothing in between, "can be merged" may be out of date.
    is_settled: bool,
    has_changed: bool,
}
impl List {
    /// The latest commit of each target branch. `None`: not known, or the pull requests do not agree.
    fn targets(&self) -> BTreeMap<String, Option<String>> {
        let mut found = BTreeMap::new();
        for p in &self.pulls {
            let commit = found.entry(p.base.branch.clone()).or_insert_with(|| p.base.sha.clone());
            if *commit != p.base.sha {
                *commit = None;
            }
        }
        found
    }
}

#[derive(Default)]
struct Content {
    owners: HashMap<String, Owner>,
    lists: HashMap<String, List>,
    rules: HashMap<String, (Date, Rules)>,
    repos: Option<(Date, Vec<RepoInfo>)>,
    /// Conflicts that Gitea confirmed when asked, by repository and number. They remain until something happens on one of the two branches.
    conflicts: HashMap<(String, i64), (String, String)>,
    /// By the server's clock, which can be different from the one here.
    server_time: Option<Date>,
}

#[derive(Default)]
pub struct Kept(Mutex<Content>);

fn is_recent(at: Date, now: Date, age: f64) -> bool {
    at.0 > now.0 - age
}

impl Kept {
    fn content(&self) -> MutexGuard<'_, Content> {
        self.0.lock().expect("no panic")
    }
    /// Something is missing. A repository may have been renamed, or the user may have lost access.
    pub fn forget(&self) {
        let mut c = self.content();
        c.owners.clear();
        c.lists.clear();
        c.repos = None;
    }

    pub fn heard(&self, time: Date) {
        // Not the latest of all: Someone may have set the clock back. Answers that overtake each other are only moments apart.
        self.content().server_time = Some(time);
    }
    /// To be asked before a search, not after it.
    pub fn server_time(&self) -> Option<Date> {
        self.content().server_time
    }

    pub fn repos(&self, now: Date) -> Option<Vec<RepoInfo>> {
        self.content().repos.as_ref().filter(|r| is_recent(r.0, now, REPOS)).map(|r| r.1.clone())
    }
    pub fn store_repos(&self, repos: &[RepoInfo], now: Date) {
        self.content().repos = Some((now, repos.to_vec()));
    }

    /// Since when to search for changes. `None`: search for everything that is open.
    pub fn since(&self, owner: &str, now: Date) -> Option<Date> {
        self.content().owners.get(owner).filter(|o| is_recent(o.loaded, now, EVERYTHING)).map(|o| Date(o.asked.0 - OVERLAP))
    }
    pub fn store_hits(&self, owner: &str, hits: &[Hit], asked: Option<Date>, now: Date) {
        let mut c = self.content();
        c.owners.remove(owner);
        // Without the server's clock there is no safe point to search from.
        if let Some(asked) = asked {
            c.owners.insert(owner.to_owned(), Owner { loaded: now, asked, hits: hits.to_vec() });
        }
        c.has_changed(hits);
    }
    /// `changes` also holds closed ones. Returns everything that is open.
    pub fn update(&self, owner: &str, changes: Vec<Hit>, asked: Option<Date>) -> Vec<Hit> {
        let mut c = self.content();
        c.has_changed(&changes);
        let ids: HashSet<i64> = changes.iter().map(|h| h.id).collect();
        let changes = changes.into_iter().filter(Hit::is_open);
        let Some(o) = c.owners.get_mut(owner) else { return changes.collect() };
        o.hits.retain(|h| !ids.contains(&h.id));
        o.hits.extend(changes);
        o.asked = asked.unwrap_or(o.asked);
        o.hits.clone()
    }

    /// The list from last time and the latest commit of each target branch back then. `None` if it has to be loaded.
    pub fn list(&self, repo: &str, now: Date) -> Option<(Vec<PullRequest>, Targets)> {
        let c = self.content();
        let l = c.lists.get(repo).filter(|l| l.is_settled && !l.has_changed && is_recent(l.loaded, now, EVERYTHING))?;
        let targets = l.targets().into_iter().map(|(branch, commit)| Some((branch, commit?))).collect::<Option<_>>()?;
        Some((l.pulls.clone(), targets))
    }
    pub fn store_list(&self, repo: &str, pulls: &[PullRequest], now: Date) {
        let mut c = self.content();
        let mut new = List { loaded: now, pulls: pulls.to_vec(), is_settled: false, has_changed: false };
        new.is_settled = c.lists.get(repo).is_some_and(|l| !l.has_changed && l.targets() == new.targets());
        c.lists.insert(repo.to_owned(), new);
    }

    /// `None` if even one is missing.
    pub fn rules(&self, repo: &str, targets: &BTreeSet<&str>, now: Date) -> Option<Rules> {
        let c = self.content();
        c.rules.get(repo).filter(|r| is_recent(r.0, now, RULES) && targets.iter().all(|t| r.1.contains_key(*t))).map(|r| r.1.clone())
    }
    pub fn store_rules(&self, repo: &str, rules: &Rules, now: Date) {
        self.content().rules.insert(repo.to_owned(), (now, rules.clone()));
    }

    pub fn knows_conflict(&self, repo: &str, p: &PullRequest) -> bool {
        self.content().conflicts.get(&(repo.to_owned(), p.number)).is_some_and(|(head, base)| *head == p.head.sha && Some(base) == p.base.sha.as_ref())
    }
    pub fn store_conflict(&self, repo: &str, p: &PullRequest) {
        if let Some(base) = &p.base.sha {
            self.content().conflicts.insert((repo.to_owned(), p.number), (p.head.sha.clone(), base.clone()));
        }
    }
}

impl Content {
    fn has_changed(&mut self, hits: &[Hit]) {
        for h in hits {
            if let Some(l) = self.lists.get_mut(h.repo()) {
                l.has_changed = true;
            }
        }
    }
}
