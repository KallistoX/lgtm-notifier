//! When there is a notification. The state is in `memory.rs`.

use super::{normal, pull::Pull, same, titles};
use crate::{
    date::Date,
    memory::{Entry, NotificationState, Status},
    message::Checks,
    settings::{Choice, FilterKind, LabelFilter, RepoLevel},
    state::Catalog,
};
use std::collections::{BTreeMap, BTreeSet};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Reason {
    New,
    Ready,
    Red,
}
impl Reason {
    /// How it is called in the settings and in what is sent.
    pub fn key(self) -> &'static str {
        match self {
            Self::New => "new",
            Self::Ready => "ready",
            Self::Red => "red",
        }
    }
}

/// Everything that is open, as far as someone wants to know.
#[derive(Clone, Debug, Default)]
pub struct Overview {
    pub pulls: Vec<Pull>,
    /// What is missing: "owner", "owner/repo" or "owner/repo#number".
    pub not_loaded: BTreeSet<String>,
    /// Open, but not loaded because of the level of their repository.
    pub left_out: BTreeSet<String>,
    /// Only among `pulls` because someone wants to see exactly this one.
    pub on_request: BTreeSet<String>,
    /// Repositories of which every open pull request is known. Only here does a missing one mean that it is no longer open.
    pub complete_repos: BTreeSet<String>,
    /// The user's repositories in which they may merge, or the server does not say otherwise.
    pub mergeable_repos: BTreeSet<String>,
    /// Asked for one by one and no longer open, or no longer visible to the user. In lower case.
    pub closed: BTreeSet<String>,
}

/// Something the user should hear about now.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Due {
    pub reason: Reason,
    pub id: String,
    pub repo: String,
    pub number: i64,
    pub title: String,
    pub checks: Option<Checks>,
    /// Ready, and nobody has heard of this pull request yet. Then this is the only notification about both.
    pub is_new: bool,
    sha: String,
}

#[derive(Clone, Debug, Default, PartialEq)]
pub struct Outcome {
    pub due: Vec<Due>,
    /// Look again at this time instead of waiting for the next regular look.
    pub look_again: Option<Date>,
}

/// Right after a push the checks are still missing, and the pull request would look ready. In seconds, like the others.
const SETTLING: f64 = 20.0;
/// How long to keep what no complete load mentions any more.
const RETENTION: f64 = 30.0 * 86400.0;
/// How far the server's clock and its search may lag behind.
const TOLERANCE: f64 = 300.0;

impl NotificationState {
    /// Notifications are off. Nobody reports what happens until they are back on.
    pub fn mute(&mut self) {
        *self = Self::default();
    }

    pub fn compare(&mut self, s: &Overview, choice: &Choice, catalog: &Catalog, now: Date) -> Outcome {
        let mut outcome = Outcome::default();
        for v in s.pulls.iter().filter(|v| !s.on_request.contains(&v.id())) {
            self.look_at(v, s, choice, catalog, now, &mut outcome);
        }

        self.pulls.retain(|id, e| {
            let is_gone = s.closed.contains(&id.to_lowercase())
                || s.complete_repos.contains(repo_of(id)) && !s.left_out.contains(id) && !s.on_request.contains(id) && !covers(&s.not_loaded, id);
            e.seen == now || !is_gone && now.0 - e.seen.0 < RETENTION
        });
        let wants_all = |repo: &str| choice.wants_all(repo, s);
        let hidden = choice.repo_levels.keys().filter(|r| choice.is_hidden(r)).cloned();
        // Whatever is not listed here was loaded this time and is known from now on.
        let missing = s.not_loaded.iter().filter(|m| {
            let repo = repo_of(m);
            self.last.is_none() || covers(&self.unseen, m) || m.contains('#') && !self.complete.contains(repo) && wants_all(repo)
        });
        self.unseen = self.unseen.iter().filter(|u| covers(&s.not_loaded, u)).chain(missing).cloned().chain(hidden).collect();
        self.complete.extend(s.complete_repos.iter().filter(|r| !covers(&s.not_loaded, r)).cloned());
        self.complete.retain(|r| wants_all(r));
        self.last = Some(now);
        outcome
    }

    fn look_at(&mut self, v: &Pull, s: &Overview, choice: &Choice, catalog: &Catalog, now: Date, outcome: &mut Outcome) {
        let id = v.id();
        let mut labels: Vec<String> = v.pr.labels().map(str::to_owned).collect();
        labels.sort_by_cached_key(|l| normal(l));
        let old = self.pulls.remove(&id);
        let same_labels = old.as_ref().is_some_and(|o| o.labels.len() == labels.len() && o.labels.iter().zip(&labels).all(|(a, b)| same(a, b)));
        // Someone added a whole repository. Then only what came later is new.
        let repo_added = self.last.is_some_and(|last| {
            !self.complete.contains(&v.repo) && choice.wants_all(&v.repo, s) && old.as_ref().map(|o| o.seen) != Some(last) && v.pr.created_at.0 <= last.0 - TOLERANCE
        });
        let quiet = self.last.is_none() || covers(&self.unseen, &id) || repo_added;
        let sha = &v.pr.head.sha;
        let mut e = old.unwrap_or_else(|| Entry { sha: sha.clone(), since: now, seen: now, labels: vec![], statuses: BTreeMap::new(), allowed: BTreeSet::new(), automatic: false });
        if e.sha != *sha {
            e.sha = sha.clone();
            e.since = now;
            e.statuses.retain(|k, _| k == Reason::New.key());
        }
        let is_automatic = v.pr.carries(&choice.automatic_labels);
        let (is_ready, is_red) = (v.is_ready(), v.is_red());
        // What applies and has not been sent, and from when on to send it.
        let mut waiting: Vec<(Reason, f64)> = vec![];

        for reason in [Reason::New, Reason::Ready, Reason::Red] {
            let k = reason.key();
            if reason == Reason::Ready {
                if is_red {
                    e.statuses.remove(k);
                } else if v.protection_unknown() {
                    // Right now nobody knows whether it is ready.
                    continue;
                }
            }
            let allowed = choice.notifies(k, &v.repo, &labels, catalog);
            let was_allowed = if allowed { !e.allowed.insert(k.to_owned()) } else { e.allowed.remove(k) };
            let applies = match reason {
                Reason::New => true,
                Reason::Ready => is_ready && !v.merges_automatically(&choice.automatic_labels),
                Reason::Red => is_red,
            };
            let status = e.statuses.get(k).copied();
            if !applies || !allowed {
                if let Some(Status::Waiting { .. }) = status {
                    e.statuses.remove(k);
                }
                continue;
            }
            // Nothing happened to the pull request, only the settings changed.
            let settings_changed = same_labels && (!was_allowed || reason == Reason::Ready && e.automatic && !is_automatic);
            let since = match status {
                Some(Status::Known {} | Status::Sent {}) => continue,
                Some(Status::Waiting { since }) => since,
                None => now,
            };
            if quiet || settings_changed {
                e.statuses.insert(k.to_owned(), Status::Known {});
                continue;
            }
            e.statuses.insert(k.to_owned(), Status::Waiting { since });
            let mut from = since.0 + (choice.delay(k) * 60) as f64;
            // A new one may be ready as well, and then one notification says both.
            if reason == Reason::Ready || reason == Reason::New && choice.notifies(Reason::Ready.key(), &v.repo, &labels, catalog) {
                from = from.max(e.since.0 + SETTLING);
            }
            waiting.push((reason, from));
        }
        let is_waiting = |r: Reason, until: f64| waiting.iter().any(|(reason, from)| *reason == r && *from <= until);
        let (is_new, ready_now) = (is_waiting(Reason::New, f64::INFINITY), is_waiting(Reason::Ready, now.0));
        for &(reason, from) in &waiting {
            if reason == Reason::New && ready_now {
                continue;
            }
            if from <= now.0 {
                outcome.due.push(Due {
                    reason,
                    id: id.clone(),
                    repo: v.repo.clone(),
                    number: v.pr.number,
                    title: titles::title(v),
                    checks: titles::checks(v),
                    is_new: is_new && reason == Reason::Ready,
                    sha: sha.clone(),
                });
            } else {
                outcome.look_again = Some(Date(outcome.look_again.map_or(from, |l| l.0.min(from))));
            }
        }
        e.labels = labels;
        e.automatic = is_automatic;
        e.seen = now;
        self.pulls.insert(id, e);
    }

    /// The relay has it. Until then it comes back with every comparison, as long as it still applies.
    pub fn accepted(&mut self, n: &Due) {
        self.set(n, Status::Sent {});
    }
    /// Nobody wants it any more, for example because the iPhone signed off.
    pub fn dropped(&mut self, n: &Due) {
        self.set(n, Status::Known {});
    }
    fn set(&mut self, n: &Due, new: Status) {
        let Some(e) = self.pulls.get_mut(&n.id).filter(|e| e.sha == n.sha) else { return };
        for reason in [Some(n.reason), n.is_new.then_some(Reason::New)].into_iter().flatten() {
            if let Some(s @ Status::Waiting { .. }) = e.statuses.get_mut(reason.key()) {
                *s = new;
            }
        }
    }
}

impl Choice {
    /// Without a choice, what the app is for counts: merging. Where the user may not do that, only their own concerns them. A hidden repository with
    /// notifications gets loaded completely.
    pub fn level(&self, repo: &str, can_merge: bool) -> RepoLevel {
        // With ntfy someone typed the names, and to Gitea upper and lower case are the same. A repository that should be hidden must not show up because of that.
        // The app takes them from Gitea, so there the first one always fits.
        let typed = || self.repo_levels.iter().find(|(name, _)| name.eq_ignore_ascii_case(repo)).map(|(_, level)| level);
        match self.repo_levels.get(repo).or_else(typed) {
            Some(RepoLevel::Hidden) if self.even_if_hidden.contains(repo) => RepoLevel::All,
            Some(level) => *level,
            None if can_merge => RepoLevel::All,
            None => RepoLevel::Mine,
        }
    }
    fn wants_all(&self, repo: &str, s: &Overview) -> bool {
        self.level(repo, s.mergeable_repos.contains(repo)) == RepoLevel::All
    }
    /// Hidden repositories are silent unless someone made an exception.
    fn is_hidden(&self, repo: &str) -> bool {
        self.level(repo, false) == RepoLevel::Hidden
    }
    fn notifies(&self, key: &str, repo: &str, labels: &[String], catalog: &Catalog) -> bool {
        let (is_on, filter) = match self.reasons.get(key) {
            Some(r) => (r.is_on, r.labels.allows(labels)),
            None => (catalog.reasons.iter().any(|r| r.key == key && r.on_by_default), true),
        };
        is_on && filter && !self.is_hidden(repo)
    }
    /// In minutes.
    fn delay(&self, key: &str) -> i64 {
        self.reasons.get(key).map_or(0, |r| r.delay)
    }
}

impl LabelFilter {
    fn allows(&self, given: &[String]) -> bool {
        let applies = if given.is_empty() { self.unlabeled } else { given.iter().any(|g| self.labels.iter().any(|l| same(g, l))) };
        match self.kind {
            FilterKind::All => true,
            FilterKind::Only => applies,
            FilterKind::Except => !applies,
        }
    }
}

/// Is it listed itself, or its repository, or that one's owner?
fn covers(names: &BTreeSet<String>, what: &str) -> bool {
    let owner = what.split('/').next().unwrap_or(what);
    [what, repo_of(what), owner].iter().any(|&n| names.contains(n))
}
/// "a/b#3" -> "a/b"
fn repo_of(id: &str) -> &str {
    id.split('#').next().unwrap_or(id)
}
