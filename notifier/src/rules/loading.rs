//! Loads what is open. Which requests are made and what an answer means is a rule as well: a mistake here makes a pull request look ready that is not.

use super::{
    answers::{Branch, BranchProtection, ChangedFile, Check, CombinedStatus, Hit, PullRequest, RepoAnswer, RepoInfo, Review},
    notifying::Overview,
    pull::Pull,
};
use crate::{
    date::Date,
    http::Failure,
    kept::{Kept, Rules, Targets},
    parallel::gather,
    settings::{Choice, RepoLevel},
};
use serde::de::DeserializeOwned;
use std::{
    collections::{BTreeMap, BTreeSet, HashSet},
    hash::Hash,
    sync::atomic::{AtomicBool, Ordering},
};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum LoadError {
    Http(u16),
    Network(Failure),
    TooLarge,
    /// The list keeps changing, or it is shorter than the server says.
    Incomplete,
    Unreadable,
    /// It is not known whose repositories to ask for.
    NoAccount,
}

pub struct Reply {
    pub body: Vec<u8>,
    /// The number of entries across all pages.
    pub total: Option<usize>,
    /// By the server's clock.
    pub time: Option<Date>,
}

pub trait Source: Sync {
    /// `path` is below `/api/v1/repos/`. Everything but 200 is an error.
    fn get(&self, path: &str, query: &[(&str, &str)]) -> Result<Reply, LoadError>;
    /// So that Gitea can check a pull request again.
    fn wait(&self);
}

/// An entry in a list that comes in pages.
pub trait Entry {
    type Id: Hash + Eq;
    fn id(&self) -> Self::Id;
}
macro_rules! entry {
    ($($name:ty),*) => { $(impl Entry for $name {
        type Id = i64;
        fn id(&self) -> i64 {
            self.id
        }
    })* };
}
entry!(Hit, RepoInfo, Check, Review);
impl Entry for PullRequest {
    type Id = i64;
    fn id(&self) -> i64 {
        self.number
    }
}
impl Entry for ChangedFile {
    type Id = String;
    fn id(&self) -> String {
        self.filename.clone()
    }
}

/// `null` stands for an empty list.
pub trait Page: DeserializeOwned {
    type Entry: Entry;
    fn entries(self) -> Vec<Self::Entry>;
}
impl<T: Entry + DeserializeOwned> Page for Option<Vec<T>> {
    type Entry = T;
    fn entries(self) -> Vec<T> {
        self.unwrap_or_default()
    }
}
impl Page for RepoAnswer {
    type Entry = RepoInfo;
    fn entries(self) -> Vec<RepoInfo> {
        self.data.unwrap_or_default()
    }
}
impl Page for CombinedStatus {
    type Entry = Check;
    fn entries(self) -> Vec<Check> {
        self.statuses.unwrap_or_default()
    }
}

/// Where to search and which level applies there.
struct Context<'a> {
    choice: &'a Choice,
    /// The user's repositories, and whether they may merge there.
    own: BTreeMap<String, bool>,
}
impl Context<'_> {
    /// Where one is not involved, one may not merge either.
    fn level(&self, repo: &str) -> RepoLevel {
        self.choice.level(repo, self.own.get(repo) == Some(&true))
    }
    fn repos(&self) -> impl Iterator<Item = &String> {
        self.own.keys().chain(self.choice.repo_levels.keys())
    }
    fn knows(&self, repo: &str) -> bool {
        self.own.contains_key(repo) || self.choice.repo_levels.contains_key(repo)
    }
    /// The owners of the repositories of which the user wants to see everything.
    fn owners(&self) -> BTreeSet<String> {
        self.repos().filter(|r| self.level(r) == RepoLevel::All).map(|r| owner_of(r).to_owned()).collect()
    }
    /// For others the owner may be gone by now.
    fn is_involved_with(&self, owner: &str) -> bool {
        self.own.keys().any(|r| owner_of(r) == owner)
    }
}
fn owner_of(repo: &str) -> &str {
    repo.split('/').next().unwrap_or(repo)
}

/// By number. `None`: no longer open.
type Loaded = Vec<(i64, Result<Option<Pull>, LoadError>)>;

/// One look at everything that is open.
pub struct Look<'a, S> {
    pub source: &'a S,
    pub kept: &'a Kept,
    /// The id of the account whose token it is.
    pub account: i64,
    pub now: Date,
}

impl<S: Source> Look<'_, S> {
    pub fn load(&self, choice: &Choice) -> Result<Overview, LoadError> {
        let mut context = self.context(choice, false)?;
        let mine = self.mine()?;
        let (mut found, is_new) = self.open(&context);
        if is_new {
            context = self.context(choice, true)?;
            found = self.open(&context).0;
        }

        let (mut o, mut hits, mut asked, mut cause) = (Overview::default(), vec![], HashSet::new(), None);
        for (owner, r) in found {
            match r {
                Ok(h) => {
                    hits.extend(h.into_iter().filter(|h| context.knows(h.repo())));
                    asked.insert(owner);
                }
                Err(e) => {
                    o.not_loaded.insert(owner);
                    cause.get_or_insert(e);
                }
            }
        }
        o.complete_repos = context.repos().filter(|r| asked.contains(owner_of(r))).cloned().collect();
        o.mergeable_repos = context.own.iter().filter(|(_, can_merge)| **can_merge).map(|(r, _)| r.clone()).collect();

        // Everything from a repository, or only some.
        let concerned: HashSet<i64> = mine.iter().map(|h| h.id).collect();
        let (mut whole, mut some, mut known) = (BTreeSet::new(), BTreeMap::<String, Vec<i64>>::new(), HashSet::new());
        for h in hits.into_iter().chain(mine).filter(|h| known.insert(h.id)) {
            let (repo, level) = (h.repo().to_owned(), context.level(h.repo()));
            if level == RepoLevel::All && o.complete_repos.contains(&repo) {
                whole.insert(repo);
            } else if level != RepoLevel::Hidden && concerned.contains(&h.id) {
                some.entry(repo).or_default().push(h.number);
            } else {
                o.left_out.insert(format!("{repo}#{}", h.number));
            }
        }
        let wanted: Vec<_> = whole.into_iter().map(|r| (r, None)).chain(some.into_iter().map(|(r, n)| (r, Some(n)))).collect();
        let parts = gather(&wanted, |(repo, numbers)| match numbers {
            Some(n) => Ok(self.some(repo, n)),
            None => self.open_pulls(repo).map(|p| self.classified(repo, &p, false)),
        });
        for ((repo, _), part) in wanted.into_iter().zip(parts) {
            match part {
                Ok(pulls) => {
                    for (number, r) in pulls {
                        match r {
                            Ok(Some(p)) => o.pulls.push(p),
                            Ok(None) => {
                                o.closed.insert(format!("{repo}#{number}").to_lowercase());
                            }
                            Err(e) => {
                                o.not_loaded.insert(format!("{repo}#{number}"));
                                cause.get_or_insert(e);
                            }
                        }
                    }
                }
                Err(e) => {
                    o.not_loaded.insert(repo);
                    cause.get_or_insert(e);
                }
            }
        }
        // If nothing arrived at all, this is an error and not an empty list.
        cause.filter(|_| o.pulls.is_empty()).map_or(Ok(o), Err)
    }

    fn fetch<T: DeserializeOwned>(&self, path: &str, query: &[(&str, &str)]) -> Result<(T, Option<usize>), LoadError> {
        let r = self.source.get(path, query)?;
        r.time.into_iter().for_each(|t| self.kept.heard(t));
        Ok((serde_json::from_slice(&r.body).map_err(|_| LoadError::Unreadable)?, r.total))
    }

    /// All pages. The server decides how many entries fit on one, so its total counts. `strict`: rather fail than hide a gap.
    ///
    /// If the total drops while paging, an entry has slipped to a page that was already read and is missing. Then start over. If the list does not settle,
    /// it counts as not loaded.
    pub fn all<P: Page>(&self, path: &str, query: &[(&str, &str)], strict: bool) -> Result<Vec<P::Entry>, LoadError> {
        for _ in 0..3 {
            if let Some(list) = self.one_pass::<P>(path, query, strict)? {
                return Ok(list);
            }
        }
        Err(LoadError::Incomplete)
    }
    /// `None` if the list became shorter meanwhile.
    fn one_pass<P: Page>(&self, path: &str, query: &[(&str, &str)], strict: bool) -> Result<Option<Vec<P::Entry>>, LoadError> {
        let (mut result, mut known, mut counted, mut latest) = (vec![], HashSet::new(), 0, None);
        for page in 1..=100 {
            let (answer, total) = self.fetch::<P>(path, &[query, &[("limit", "50"), ("page", &page.to_string())]].concat())?;
            if total.zip(latest).is_some_and(|(t, l)| t < l) {
                return Ok(None);
            }
            latest = total.or(latest);
            let part = answer.entries();
            counted += part.len();
            let is_last = part.is_empty() || total.is_some_and(|t| counted >= t);
            // If the list shifts while paging, an entry comes twice.
            result.extend(part.into_iter().filter(|e| known.insert(e.id())));
            if is_last {
                return if strict && total.is_some_and(|t| result.len() < t) { Err(LoadError::Incomplete) } else { Ok(Some(result)) };
            }
        }
        Err(LoadError::TooLarge)
    }

    /// `again`: also if the list is still known from before.
    fn context<'a>(&self, choice: &'a Choice, again: bool) -> Result<Context<'a>, LoadError> {
        let repos = match self.kept.repos(self.now).filter(|_| !again) {
            Some(r) => r,
            // With zero or less, Gitea would return all repositories on the server.
            None if self.account <= 0 => return Err(LoadError::NoAccount),
            None => {
                let r = self.all::<RepoAnswer>("search", &[("uid", &self.account.to_string()), ("sort", "alpha")], false)?;
                self.kept.store_repos(&r, self.now);
                r
            }
        };
        Ok(Context { choice, own: repos.into_iter().rev().map(|r| (r.full_name.clone(), r.can_merge())).collect() })
    }

    /// Only to be used by the two below: Without an owner and without a relation to the user, Gitea returns the pull requests of all public repositories on
    /// the server.
    fn search(&self, query: &[(&str, &str)]) -> Result<Vec<Hit>, LoadError> {
        self.all::<Option<Vec<Hit>>>("issues/search", &[&[("type", "pulls")], query].concat(), false)
    }
    /// One search per owner, which includes their other repositories. One per repository would mean far more requests, and the counter of open pull requests
    /// in the repository list is not reliable.
    fn search_owner(&self, owner: &str, context: &Context, query: &[(&str, &str)]) -> Result<Vec<Hit>, LoadError> {
        match self.search(&[&[("owner", owner)], query].concat()) {
            Err(LoadError::Http(400)) if !context.is_involved_with(owner) => Ok(vec![]),
            r => r,
        }
    }
    /// Everything that is open, by owner. After the first time it only asks for what changed since the last look. The second one: something changed in a
    /// repository that is not in the list, so it may be a new one.
    #[allow(clippy::type_complexity)]
    fn open(&self, context: &Context) -> (Vec<(String, Result<Vec<Hit>, LoadError>)>, bool) {
        let is_new = AtomicBool::new(false);
        let owners = Vec::from_iter(context.owners());
        let found = gather(&owners, |owner| {
            // To Gitea, that would mean: all.
            if owner.is_empty() {
                return Ok(vec![]);
            }
            let asked = self.kept.server_time();
            let Some(since) = self.kept.since(owner, self.now) else {
                let hits = self.search_owner(owner, context, &[("state", "open")])?;
                self.kept.store_hits(owner, &hits, asked, self.now);
                return Ok(hits);
            };
            // Closed ones as well, otherwise nothing would say that they are gone.
            let changes = self.search_owner(owner, context, &[("state", "all"), ("since", &since.text())])?;
            is_new.fetch_or(changes.iter().any(|h| !context.knows(h.repo())), Ordering::Relaxed);
            Ok(self.kept.update(owner, changes, asked))
        });
        (owners.into_iter().zip(found).collect(), is_new.into_inner())
    }
    /// What concerns the user, no matter in which repository. Several filters in one request would all have to match at once. Whoever has reviewed no longer
    /// counts as requested, hence `reviewed` as well (Gitea 28.4.0). If one fails, everything fails: Otherwise the very pull request that waits for the user
    /// might be missing.
    fn mine(&self) -> Result<Vec<Hit>, LoadError> {
        let found = gather(&["created", "assigned", "review_requested", "reviewed"], |filter| self.search(&[("state", "open"), (filter, "true")]));
        found.into_iter().collect::<Result<Vec<_>, _>>().map(|f| f.concat())
    }

    /// Only these pull requests.
    fn some(&self, repo: &str, numbers: &[i64]) -> Loaded {
        let found = gather(numbers, |n| self.pull(repo, *n));
        let present: Vec<PullRequest> = found.iter().flatten().cloned().collect();
        // In the same order, without those that did not arrive.
        let mut next = self.classified(repo, &present, true).into_iter();
        numbers.iter().zip(found).map(|(n, r)| (*n, r.and_then(|_| next.next().expect("one for each").1))).collect()
    }
    fn pull(&self, repo: &str, number: i64) -> Result<PullRequest, LoadError> {
        self.fetch(&format!("{repo}/pulls/{number}"), &[]).map(|a| a.0)
    }

    fn open_pulls(&self, repo: &str) -> Result<Vec<PullRequest>, LoadError> {
        if let Some((pulls, targets)) = self.kept.list(repo, self.now)
            && self.is_unchanged(repo, &pulls, &targets)
        {
            return Ok(pulls);
        }
        let pulls = self.all::<Option<Vec<PullRequest>>>(&format!("{repo}/pulls"), &[("state", "open")], false)?;
        self.kept.store_list(repo, &pulls, self.now);
        Ok(pulls)
    }
    /// Whether the target branches are where they were, and no conflict is in doubt.
    fn is_unchanged(&self, repo: &str, pulls: &[PullRequest], targets: &Targets) -> bool {
        let is_known = pulls.iter().all(|p| !p.may_conflict() || self.kept.knows_conflict(repo, p));
        is_known && gather(targets, |(branch, commit)| self.branch(repo, branch).is_ok_and(|b| b.commit.is_some_and(|c| c.id == *commit))).into_iter().all(|same| same)
    }

    /// Uses kept rules as long as no pull request looks ready. Otherwise only fresh ones count, and if they changed, it starts over.
    ///
    /// `is_single`: the pull requests already come from a request for them on their own.
    fn classified(&self, repo: &str, pulls: &[PullRequest], is_single: bool) -> Loaded {
        let classify = |rules: &Rules| gather(&self.rechecked(repo, pulls, is_single), |p| (p.number, self.assembled(repo, p, rules)));
        let targets: BTreeSet<&str> = pulls.iter().map(|p| p.base.branch.as_str()).collect();
        let kept = self.kept.rules(repo, &targets, self.now).map(|rules| (classify(&rules), rules));
        let looks_ready = |l: &Loaded| l.iter().any(|(_, r)| matches!(r, Ok(Some(p)) if p.step().is_some()));
        let earlier = match kept {
            Some((result, _)) if !looks_ready(&result) => return result,
            other => other,
        };
        let rules = self.protection(repo, &targets);
        self.kept.store_rules(repo, &rules, self.now);
        match earlier {
            Some((result, kept)) if targets.iter().all(|t| kept.get(*t) == rules.get(*t)) => result,
            _ => classify(&rules),
        }
    }

    /// `None`: no longer open.
    fn assembled(&self, repo: &str, p: &PullRequest, rules: &Rules) -> Result<Option<Pull>, LoadError> {
        if !p.is_open() {
            return Ok(None);
        }
        let rule = rules.get(&p.base.branch);
        let checks = self.all::<CombinedStatus>(&format!("{repo}/commits/{}/status", p.head.sha), &[], true);
        let files = match rule {
            Some(r) if r.knows_files() => self.all::<Option<Vec<ChangedFile>>>(&format!("{repo}/pulls/{}/files", p.number), &[], true),
            _ => Ok(vec![]),
        };
        // Not `strict`: Gitea counts pending reviews by others but does not show them (28.5.0).
        let reviews = match rule {
            Some(r) if r.approvals() > 0 => self.all::<Option<Vec<Review>>>(&format!("{repo}/pulls/{}/reviews", p.number), &[], false),
            _ => Ok(vec![]),
        };
        Ok(Some(Pull::new(repo.to_owned(), p.clone(), checks?, &files?, rule.cloned(), &reviews?)))
    }

    /// After a merge, all pull requests with the same target count as not mergeable until Gitea has checked them again. If nothing has happened on one for
    /// seven days, Gitea waits until someone requests it on its own (`services/pull/check.go`, 28.5.0). The result is there shortly after.
    fn rechecked(&self, repo: &str, pulls: &[PullRequest], is_single: bool) -> Vec<PullRequest> {
        let is_open = |p: &PullRequest| p.is_open() && p.may_conflict();
        // If it fails, what is already there has to do.
        let ask = |p: &PullRequest| self.pull(repo, p.number).ok();
        let first = gather(pulls, |p| {
            if !is_open(p) || self.kept.knows_conflict(repo, p) {
                return (p.clone(), false);
            }
            let new = if is_single { Some(p.clone()) } else { ask(p) };
            let is_in_doubt = new.as_ref().is_some_and(is_open);
            (new.unwrap_or_else(|| p.clone()), is_in_doubt)
        });
        // Once for all of them: after a merge there can be many.
        if first.iter().any(|(_, is_in_doubt)| *is_in_doubt) {
            self.source.wait();
        }
        gather(&first, |(p, is_in_doubt)| {
            let Some(new) = is_in_doubt.then(|| ask(p)).flatten() else { return p.clone() };
            if is_open(&new) {
                self.kept.store_conflict(repo, &new);
            }
            new
        })
    }

    /// The rule for each target branch. If one is missing, it could not be read.
    ///
    /// Gitea only shows the rules to those who administer the repository. Everyone else learns the most important part from the branch, but only after a clear
    /// no. After an outage the protected files would be missing otherwise.
    fn protection(&self, repo: &str, targets: &BTreeSet<&str>) -> Rules {
        let rules = self.fetch::<Option<Vec<BranchProtection>>>(&format!("{repo}/branch_protections"), &[]);
        let targets: Vec<&str> = targets.iter().copied().collect();
        let found = gather(&targets, |target| match &rules {
            Ok((all, _)) => BranchProtection::for_branch(all.as_deref().unwrap_or_default(), target, || self.branch(repo, target)).ok(),
            Err(LoadError::Http(403)) => self.branch(repo, target).ok().map(BranchProtection::from),
            Err(_) => None,
        });
        targets.into_iter().zip(found).filter_map(|(t, rule)| Some((t.to_owned(), rule?))).collect()
    }
    fn branch(&self, repo: &str, name: &str) -> Result<Branch, LoadError> {
        self.fetch(&format!("{repo}/branches/{name}"), &[]).map(|a| a.0)
    }
}
