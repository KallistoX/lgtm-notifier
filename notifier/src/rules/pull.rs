//! A pull request with everything that is needed to decide whether it can be merged.

use super::{
    answers::{BranchProtection, ChangedFile, Check, CheckState, PullRequest, Review},
    glob,
};
use std::collections::BTreeSet;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Step {
    Merge,
    /// By overriding. Nothing is missing, it only changes protected files.
    Protected,
}

#[derive(Clone, Debug)]
pub struct Pull {
    /// "owner/repo"
    pub repo: String,
    pub pr: PullRequest,
    pub checks: Vec<Check>,
    /// `None` if the rules could not be read, and the default if none applies.
    protection: Option<BranchProtection>,
    /// A required check has not reported anything for this head yet.
    missing_required: bool,
    /// Then only those who administer the repository can merge the pull request, and only by overriding. A rule can forbid even that (Gitea 28.4.0).
    changes_protected: bool,
    missing_approvals: i64,
    changes_requested: bool,
}

impl Pull {
    /// `files` are only needed if the rule protects some, and `reviews` if it demands approvals.
    pub fn new(repo: String, pr: PullRequest, checks: Vec<Check>, files: &[ChangedFile], protection: Option<BranchProtection>, reviews: &[Review]) -> Self {
        let p = protection.as_ref();
        Self {
            missing_required: p.is_some_and(|p| p.required().iter().any(|pattern| !checks.iter().any(|c| glob::matches(&c.context, pattern, "")))),
            changes_protected: p.is_some_and(|p| p.protects_any(files)),
            missing_approvals: p.map_or(0, |p| p.missing_approvals(reviews)),
            changes_requested: p.is_some_and(|p| p.is_rejected(reviews)),
            repo,
            pr,
            checks,
            protection,
        }
    }

    /// The number of the pull request alone exists in every repository.
    pub fn id(&self) -> String {
        format!("{}#{}", self.repo, self.pr.number)
    }

    /// Then nobody knows which checks are required.
    pub fn protection_unknown(&self) -> bool {
        self.protection.is_none()
    }
    /// There was no way to find out whether the pull request changes protected files. If so, Gitea may refuse to merge it.
    pub fn files_unknown(&self) -> bool {
        self.protection.as_ref().is_some_and(|p| p.from_branch_only == Some(true))
    }

    pub fn red_checks(&self) -> impl Iterator<Item = &Check> {
        self.checks.iter().filter(|c| c.state() == CheckState::Red)
    }
    fn has(&self, state: CheckState) -> bool {
        self.checks.iter().any(|c| c.state() == state)
    }
    /// A draft or a conflict. After the merge neither of them means anything any more.
    fn not_mergeable(&self) -> bool {
        self.pr.merged != Some(true) && (self.pr.draft == Some(true) || self.pr.mergeable == Some(false))
    }
    /// If the rule demands checks without naming them, Gitea refuses a pull request that has none at all.
    fn required_pending(&self) -> bool {
        self.missing_required || self.protection.as_ref().is_some_and(BranchProtection::requires_checks) && self.checks.is_empty()
    }
    /// Something is in the way that neither time nor a label takes away.
    fn needs_someone(&self) -> bool {
        self.not_mergeable() || self.has(CheckState::Red) || self.protection_unknown() || self.changes_requested
    }

    /// The button in the app. `None`: it cannot be merged.
    pub fn step(&self) -> Option<Step> {
        let p = self.protection.as_ref()?;
        let waits = self.has(CheckState::Open) || self.required_pending() || self.missing_approvals > 0 || p.user_can_merge == Some(false);
        if !self.pr.is_open() || self.needs_someone() || waits {
            return None;
        }
        if !self.changes_protected {
            return Some(Step::Merge);
        }
        p.allows_override().then_some(Step::Protected)
    }
    /// Checks failed, and someone has to look.
    pub fn is_red(&self) -> bool {
        self.pr.is_open() && self.has(CheckState::Red)
    }
    /// `labels`: with one of these, a pull request is merged automatically. The label only shows the intention. Gitea only accepts protected files from those
    /// who are allowed to. Without any check there is nothing the automatic would wait for.
    pub fn merges_automatically(&self, labels: &BTreeSet<String>) -> bool {
        !self.needs_someone() && (!self.checks.is_empty() || self.required_pending()) && !self.changes_protected && self.missing_approvals == 0 && self.pr.carries(labels)
    }
}
