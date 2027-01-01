//! The settings name repositories, and someone can rename those in Gitea. Gitea's number of a repository stays. So this remembers which one each name meant,
//! and applies what was chosen for it to the name it has now.

use crate::{
    json,
    keys::{base64url, sha256},
    settings::Choice,
};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, BTreeSet};

/// What Gitea calls each repository right now, by its number.
pub type Names = BTreeMap<i64, String>;

/// Which repositories the settings mean.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct Meant {
    /// By the name in the settings. Missing: nobody has seen it yet.
    pub numbers: BTreeMap<String, i64>,
    /// For which settings. Newer ones may already use the new names.
    pub settings: String,
}

/// Tells whether it is still the same, as far as it is about single repositories. Empty: there is nothing about any.
fn fingerprint(c: &Choice) -> String {
    if c.repo_levels.is_empty() && c.even_if_hidden.is_empty() { String::new() } else { base64url(sha256(&json::sorted(&(&c.repo_levels, &c.even_if_hidden)))) }
}

/// Someone may have typed the name, and to Gitea upper and lower case are the same.
fn number_of(name: &str, names: &Names) -> Option<i64> {
    let find = |fits: &dyn Fn(&str) -> bool| names.iter().find(|(_, n)| fits(n)).map(|(number, _)| *number);
    find(&|n| n == name).or_else(|| find(&|n| n.eq_ignore_ascii_case(name)))
}

impl Meant {
    pub fn is_empty(&self) -> bool {
        *self == Self::default()
    }
    pub fn is_for(&self, c: &Choice) -> bool {
        self.settings == fingerprint(c)
    }

    /// The settings with the names from now, and what to remember for the next time.
    pub fn applied(&self, c: &Choice, names: &Names) -> (Self, Choice) {
        let chosen: BTreeSet<&String> = c.repo_levels.keys().chain(&c.even_if_hidden).collect();
        let is_same = self.is_for(c);
        let mut numbers = BTreeMap::new();
        for &name in &chosen {
            let still_means = |number: &i64| match names.get(number) {
                // Deleted, or out of sight. If another one has the name by now, the settings are about that one.
                None => number_of(name, names).is_none(),
                // Newer settings that use the new name as well already know about it.
                Some(new) => new == name || is_same || !chosen.contains(new),
            };
            if let Some(number) = self.numbers.get(name).copied().filter(still_means).or_else(|| number_of(name, names)) {
                numbers.insert(name.clone(), number);
            }
        }
        // The settings name it the way it is called now, too. Then that counts, and the old name is free for another one.
        let freed: Vec<String> =
            numbers.iter().filter(|(name, n)| names.get(n).is_some_and(|new| new != *name && numbers.get(new) == Some(n))).map(|(name, _)| name.clone()).collect();
        for name in freed {
            match number_of(&name, names) {
                Some(number) => numbers.insert(name, number),
                None => numbers.remove(&name),
            };
        }

        // Whose choice applies to which name. What already has the right one comes first.
        let now = |name: &String| numbers.get(name).and_then(|n| names.get(n)).unwrap_or(name).clone();
        let (right, old): (Vec<&String>, Vec<&String>) = chosen.iter().partition(|name| now(name) == ***name);
        let mut from = BTreeMap::new();
        for name in right.into_iter().chain(old) {
            from.entry(now(name)).or_insert(name);
        }
        let repo_levels = from.iter().filter_map(|(new, name)| Some((new.clone(), *c.repo_levels.get(*name)?))).collect();
        let even_if_hidden = from.iter().filter(|(_, name)| c.even_if_hidden.contains(**name)).map(|(new, _)| new.clone()).collect();
        (Self { numbers, settings: fingerprint(c) }, Choice { repo_levels, even_if_hidden, ..c.clone() })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::settings::RepoLevel::{self, All, Hidden, Mine};

    fn names(n: &[(i64, &str)]) -> Names {
        n.iter().map(|(number, name)| (*number, (*name).into())).collect()
    }
    fn levels(l: &[(&str, RepoLevel)]) -> Choice {
        Choice { repo_levels: l.iter().map(|(name, level)| ((*name).into(), *level)).collect(), ..Choice::default() }
    }
    /// The same settings all the time.
    fn after(c: &Choice, looks: &[&[(i64, &str)]]) -> Choice {
        let (mut meant, mut applied) = (Meant::default(), c.clone());
        for look in looks {
            (meant, applied) = meant.applied(c, &names(look));
        }
        applied
    }

    #[test]
    fn nothing_was_renamed() {
        let c = Choice { even_if_hidden: ["a/b".into()].into(), ..levels(&[("a/b", Hidden), ("a/gone", Mine)]) };
        assert_eq!(after(&c, &[&[(1, "a/b"), (2, "a/c")], &[(1, "a/b")], &[]]), c);
        let (meant, applied) = Meant::default().applied(&Choice::default(), &names(&[(1, "a/b")]));
        assert!(meant.is_empty() && applied == Choice::default());
    }

    #[test]
    fn a_new_name() {
        let mut c = Choice { even_if_hidden: ["a/b".into()].into(), ..levels(&[("a/b", Hidden), ("a/c", Mine)]) };
        let moved = after(&c, &[&[(1, "a/b"), (2, "a/c")], &[(1, "x/new"), (2, "a/c")]]);
        assert_eq!(moved, Choice { even_if_hidden: ["x/new".into()].into(), ..levels(&[("x/new", Hidden), ("a/c", Mine)]) });
        // Only upper and lower case.
        c = Choice { even_if_hidden: ["a/b".into()].into(), ..levels(&[("a/b", Hidden)]) };
        assert_eq!(after(&c, &[&[(1, "a/b")], &[(1, "A/b")]]), Choice { even_if_hidden: ["A/b".into()].into(), ..levels(&[("A/b", Hidden)]) });
        // Twice, and back again.
        let c = levels(&[("a/b", Hidden)]);
        assert_eq!(after(&c, &[&[(1, "a/b")], &[(1, "a/c")], &[(1, "a/d")]]), levels(&[("a/d", Hidden)]));
        assert_eq!(after(&c, &[&[(1, "a/b")], &[(1, "a/c")], &[(1, "a/b")]]), c);
    }

    #[test]
    fn nobody_knows_what_it_was() {
        // The memory comes from an older version, and it was renamed before.
        let c = levels(&[("a/b", Hidden)]);
        assert_eq!(after(&c, &[&[(1, "a/c")]]), c);
        // Out of sight for a while.
        assert_eq!(after(&c, &[&[(1, "a/b")], &[], &[(1, "a/c")]]), levels(&[("a/c", Hidden)]));
    }

    #[test]
    fn another_one_gets_the_old_name() {
        let c = levels(&[("a/b", Hidden)]);
        assert_eq!(after(&c, &[&[(1, "a/b")], &[(1, "a/c"), (2, "a/b")]]), levels(&[("a/c", Hidden)]));
        // Deleted and created again. Then it is the one that is meant.
        let again: [&[(i64, &str)]; 3] = [&[(1, "a/b")], &[(2, "a/b")], &[(2, "a/c")]];
        assert_eq!(after(&c, &again[..2]), c);
        assert_eq!(after(&c, &again), levels(&[("a/c", Hidden)]));
    }

    #[test]
    fn two_swap_their_names() {
        let c = levels(&[("a/b", Hidden), ("a/c", All)]);
        let (before, swapped) = (names(&[(1, "a/b"), (2, "a/c")]), names(&[(1, "a/c"), (2, "a/b")]));
        let (meant, _) = Meant::default().applied(&c, &before);
        let (meant, applied) = meant.applied(&c, &swapped);
        let expected = levels(&[("a/c", Hidden), ("a/b", All)]);
        assert_eq!(applied, expected);
        // The app has noticed and sends it that way itself. That must not swap it back.
        let (meant, applied) = meant.applied(&expected, &swapped);
        assert_eq!(applied, expected);
        assert_eq!(meant.applied(&expected, &swapped).1, expected);
        // All three in a circle.
        let c = levels(&[("a/b", Hidden), ("a/c", All), ("a/d", Mine)]);
        let circle: [&[(i64, &str)]; 2] = [&[(1, "a/b"), (2, "a/c"), (3, "a/d")], &[(1, "a/c"), (2, "a/d"), (3, "a/b")]];
        assert_eq!(after(&c, &circle), levels(&[("a/c", Hidden), ("a/d", All), ("a/b", Mine)]));
    }

    #[test]
    fn newer_settings_with_the_new_name_win() {
        let old = levels(&[("a/b", Hidden)]);
        let (meant, _) = Meant::default().applied(&old, &names(&[(1, "a/b")]));
        let now = names(&[(1, "a/c"), (2, "a/b")]);
        for new in [levels(&[("a/c", All)]), levels(&[("a/b", Hidden), ("a/c", All)])] {
            let (next, applied) = meant.applied(&new, &now);
            assert_eq!(applied, new);
            assert_eq!(next.applied(&new, &now).1, new);
        }
        // Something else has changed, by an app that does not know about the new name.
        let other = levels(&[("a/b", Hidden), ("x/y", Mine)]);
        assert_eq!(meant.applied(&other, &now).1, levels(&[("a/c", Hidden), ("x/y", Mine)]));
    }

    /// The app was there before this notifier, which still has the names from before.
    #[test]
    fn the_settings_were_faster() {
        let (meant, _) = Meant::default().applied(&levels(&[("a/b", Hidden)]), &names(&[(1, "a/b")]));
        let new = levels(&[("a/b", All), ("a/c", Hidden)]);
        let (meant, _) = meant.applied(&new, &names(&[(1, "a/b")]));
        assert_eq!(meant.applied(&new, &names(&[(1, "a/c"), (2, "a/b")])).1, new);
    }

    #[test]
    fn typed_names() {
        let c = levels(&[("big/quiet", Hidden)]);
        assert_eq!(after(&c, &[&[(1, "Big/Quiet")]]), levels(&[("Big/Quiet", Hidden)]));
        assert_eq!(after(&c, &[&[(1, "Big/Quiet")], &[(1, "Big/Loud")]]), levels(&[("Big/Loud", Hidden)]));
        // Typed twice: the one that is spelled right.
        assert_eq!(after(&levels(&[("Big/Quiet", Mine), ("big/quiet", Hidden)]), &[&[(1, "Big/Quiet")]]), levels(&[("Big/Quiet", Mine)]));
    }
}
