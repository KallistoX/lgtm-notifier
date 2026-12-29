//! What the rules read from Gitea. A new field may only be used in this folder, see `RuleGuardTests`. If one of these is something else than expected, the
//! whole answer is unreadable, like in Swift.

use super::same;
use crate::{
    date::Date,
    json::strict::{address, maybe_time, maybe_whole, time, whole},
};
use serde::Deserialize;

#[derive(Clone, Debug, Deserialize)]
pub struct Label {
    pub name: String,
}
#[derive(Clone, Debug, Deserialize)]
pub struct User {
    pub login: String,
}
#[derive(Clone, Debug, Deserialize)]
pub struct Head {
    pub sha: String,
    #[serde(rename = "ref")]
    pub branch: String,
}
#[derive(Clone, Debug, Deserialize)]
pub struct Repo {
    pub full_name: String,
}
/// The branch that is merged into. It decides which protection rule applies.
#[derive(Clone, Debug, Deserialize)]
pub struct Base {
    #[serde(rename = "ref")]
    pub branch: String,
    pub repo: Option<Repo>,
    /// The latest commit of this branch.
    pub sha: Option<String>,
}

#[derive(Clone, Debug, Deserialize)]
pub struct PullRequest {
    #[serde(deserialize_with = "whole")]
    pub number: i64,
    pub title: String,
    pub body: Option<String>,
    #[serde(deserialize_with = "address")]
    pub html_url: String,
    #[serde(deserialize_with = "time")]
    pub created_at: Date,
    #[serde(deserialize_with = "time")]
    pub updated_at: Date,
    pub draft: Option<bool>,
    pub mergeable: Option<bool>,
    pub state: Option<String>,
    pub merged: Option<bool>,
    #[serde(default, deserialize_with = "maybe_time")]
    pub merged_at: Option<Date>,
    /// Missing if the account no longer exists.
    pub merged_by: Option<User>,
    pub labels: Option<Vec<Label>>,
    pub user: User,
    pub head: Head,
    pub base: Base,
    /// The latest commit that both branches have.
    pub merge_base: Option<String>,
}
impl PullRequest {
    pub fn is_open(&self) -> bool {
        self.merged != Some(true) && self.state.as_deref() != Some("closed")
    }
    /// The target branch has commits that are missing here. If Gitea does not say it, they are not.
    pub fn is_behind(&self) -> bool {
        let known = |c: Option<&String>| c.is_some_and(|c| !c.is_empty());
        known(self.merge_base.as_ref()) && known(self.base.sha.as_ref()) && self.merge_base != self.base.sha
    }
    /// Also `false` while Gitea is still checking.
    pub fn may_conflict(&self) -> bool {
        self.draft != Some(true) && self.mergeable == Some(false)
    }
    pub fn labels(&self) -> impl Iterator<Item = &str> {
        self.labels.iter().flatten().map(|l| l.name.as_str())
    }
    pub fn carries<'a>(&self, names: impl IntoIterator<Item = &'a String>) -> bool {
        names.into_iter().any(|n| self.labels().any(|l| same(l, n)))
    }
}

#[derive(Clone, Debug, Deserialize)]
pub struct Check {
    /// Exists per commit and changes with every new report. The `context` is no good: Two workflows can have the same name.
    #[serde(deserialize_with = "whole")]
    pub id: i64,
    pub context: String,
    pub status: String,
    pub description: Option<String>,
    pub target_url: Option<String>,
}
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CheckState {
    Red,
    Open,
    Green,
    Skipped,
}
impl Check {
    pub fn state(&self) -> CheckState {
        match self.status.as_str() {
            "success" => CheckState::Green,
            "skipped" => CheckState::Skipped,
            "failure" | "error" => CheckState::Red,
            // "warning" and anything unknown, too: never silently take it for green.
            _ => CheckState::Open,
        }
    }
    pub fn is_green(&self) -> bool {
        self.state() == CheckState::Green
    }
}

#[derive(Clone, Debug, Deserialize)]
pub struct ChangedFile {
    pub filename: String,
    pub status: String,
    #[serde(deserialize_with = "whole")]
    pub additions: i64,
    #[serde(deserialize_with = "whole")]
    pub deletions: i64,
    /// The old name if the pull request renames the file.
    pub previous_filename: Option<String>,
}

/// A review of a pull request.
#[derive(Clone, Debug, Deserialize)]
pub struct Review {
    #[serde(deserialize_with = "whole")]
    pub id: i64,
    pub state: String,
    pub official: Option<bool>,
    pub stale: Option<bool>,
    pub dismissed: Option<bool>,
}
impl Review {
    /// Only the latest opinion of someone who matters to the rule. Gitea decides which one that is.
    fn counts(&self) -> bool {
        self.official == Some(true) && self.dismissed != Some(true)
    }
    pub fn approves(&self) -> bool {
        self.counts() && self.state == "APPROVED"
    }
    pub fn requests_changes(&self) -> bool {
        self.counts() && self.state == "REQUEST_CHANGES"
    }
}

#[derive(Clone, Debug, Deserialize)]
pub struct Commit {
    pub id: String,
}
/// A branch the way everyone who sees the repository may read it. If a field is missing, none of it counts.
#[derive(Clone, Debug, Deserialize)]
pub struct Branch {
    pub protected: bool,
    #[serde(deserialize_with = "whole")]
    pub required_approvals: i64,
    pub enable_status_check: bool,
    pub status_check_contexts: Option<Vec<String>>,
    /// Whether the user may merge here, also according to the list in the rule.
    pub user_can_merge: bool,
    /// The latest one.
    pub commit: Option<Commit>,
}

/// A hit in the search for pull requests.
#[derive(Clone, Debug, Deserialize)]
pub struct Hit {
    #[serde(deserialize_with = "whole")]
    pub id: i64,
    #[serde(deserialize_with = "whole")]
    pub number: i64,
    pub repository: Repo,
    pub state: Option<String>,
}
impl Hit {
    pub fn is_open(&self) -> bool {
        self.state.as_deref() != Some("closed")
    }
    pub fn repo(&self) -> &str {
        &self.repository.full_name
    }
}

#[derive(Clone, Debug, Deserialize)]
pub struct Permissions {
    pub admin: Option<bool>,
    pub push: Option<bool>,
}
/// A repository of the user.
#[derive(Clone, Debug, Deserialize)]
pub struct RepoInfo {
    #[serde(deserialize_with = "whole")]
    pub id: i64,
    pub full_name: String,
    pub permissions: Option<Permissions>,
}
impl RepoInfo {
    /// If the server does not say so, they may.
    pub fn can_merge(&self) -> bool {
        self.permissions.as_ref().is_none_or(|p| p.admin == Some(true) || p.push != Some(false))
    }
}
#[derive(Debug, Deserialize)]
pub struct RepoAnswer {
    pub data: Option<Vec<RepoInfo>>,
}

/// All checks of a commit.
#[derive(Debug, Deserialize)]
pub struct CombinedStatus {
    pub statuses: Option<Vec<Check>>,
}

/// A protection rule.
#[derive(Clone, Debug, Default, PartialEq, Eq, Deserialize)]
pub struct BranchProtection {
    pub rule_name: Option<String>,
    pub enable_status_check: Option<bool>,
    pub status_check_contexts: Option<Vec<String>>,
    pub protected_file_patterns: Option<String>,
    /// Forbids bypassing the rule even to those who administer the repository.
    pub block_admin_merge_override: Option<bool>,
    #[serde(default, deserialize_with = "maybe_whole")]
    pub required_approvals: Option<i64>,
    pub ignore_stale_approvals: Option<bool>,
    pub block_on_rejected_reviews: Option<bool>,
    /// A pull request has to have every commit of the target branch.
    pub block_on_outdated_branch: Option<bool>,
    /// Only those on a list may merge. Only `Branch` says whether the user is one of them.
    pub enable_merge_whitelist: Option<bool>,
    /// Gitea says this and the next one only about a `Branch`. The sample data of the app has them here.
    pub user_can_merge: Option<bool>,
    /// The rule exists, but only what `Branch` says about it could be read.
    pub from_branch_only: Option<bool>,
}
