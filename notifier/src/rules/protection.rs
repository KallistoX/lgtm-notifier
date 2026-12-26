//! Compared the way Gitea 28.4.0 does it (`protected_branch.go`, `commit_status.go`).

use super::{
    answers::{Branch, BranchProtection, ChangedFile, Review},
    glob::{self, Glob},
    lowercase, same_letters,
    titles::trimmed,
};

/// Gitea does not mention protected files and some other things here (28.5.0).
impl From<Branch> for BranchProtection {
    fn from(b: Branch) -> Self {
        Self {
            enable_status_check: Some(b.enable_status_check),
            status_check_contexts: b.status_check_contexts,
            required_approvals: Some(b.required_approvals),
            user_can_merge: Some(b.user_can_merge),
            from_branch_only: Some(b.protected),
            ..Self::default()
        }
    }
}

/// The default is: It is known that no rule applies.
impl BranchProtection {
    pub fn requires_checks(&self) -> bool {
        self.enable_status_check == Some(true)
    }
    pub fn required(&self) -> &[String] {
        if self.requires_checks() { self.status_check_contexts.as_deref().unwrap_or_default() } else { &[] }
    }
    fn file_patterns(&self) -> Vec<String> {
        lowercase(self.protected_file_patterns.as_deref().unwrap_or_default()).split(';').map(|p| trimmed(p).to_owned()).filter(|p| !p.is_empty()).collect()
    }
    /// Only then it matters which files a pull request changes.
    pub fn knows_files(&self) -> bool {
        !self.file_patterns().is_empty()
    }
    /// If Gitea does not say anything about it, it counts as forbidden.
    pub fn allows_override(&self) -> bool {
        self.block_admin_merge_override == Some(false)
    }
    pub fn approvals(&self) -> i64 {
        self.required_approvals.unwrap_or(0).max(0)
    }
    /// Unless the rule says that stale approvals expire, they count.
    pub fn missing_approvals(&self, reviews: &[Review]) -> i64 {
        let given = reviews.iter().filter(|r| r.approves() && !(self.ignore_stale_approvals == Some(true) && r.stale == Some(true))).count();
        (self.approvals() - given as i64).max(0)
    }
    /// If it cannot be read whether requested changes block, they do.
    pub fn is_rejected(&self, reviews: &[Review]) -> bool {
        self.block_on_rejected_reviews != Some(false) && reviews.iter().any(Review::requests_changes)
    }
    /// Whoever renames a protected file changes it, too.
    pub fn protects_any(&self, files: &[ChangedFile]) -> bool {
        let patterns = self.file_patterns();
        let protects = |path: &String| patterns.iter().any(|p| glob::matches(&lowercase(path), p, "./"));
        files.iter().any(|f| protects(&f.filename) || f.previous_filename.as_ref().is_some_and(protects))
    }

    fn is_valid_for(&self, branch: &str) -> bool {
        let Some(name) = &self.rule_name else { return false };
        if !glob::is_pattern(name) {
            return same_letters(name, branch);
        }
        // Gitea takes an incomplete pattern literally.
        Glob::new(name, "/").map_or(name == branch, |g| g.matches(branch))
    }

    /// Gitea already sends the rules in its own order, the first one that matches applies. `ask` for the branch only if there is a list of who may merge.
    /// There can be teams on it, too, and only Gitea knows whether the user belongs to one.
    pub fn for_branch<E>(rules: &[Self], branch: &str, ask: impl FnOnce() -> Result<Branch, E>) -> Result<Self, E> {
        let rule = rules.iter().find(|r| r.is_valid_for(branch)).cloned().unwrap_or_default();
        if rule.enable_merge_whitelist != Some(true) {
            return Ok(rule);
        }
        ask().map(|b| Self { user_can_merge: Some(b.user_can_merge), ..rule })
    }
}
