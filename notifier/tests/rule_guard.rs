//! What decides stays in `src/rules/`, because only there the cases and the comparison look.

use std::{
    collections::BTreeSet,
    fs,
    path::{Path, PathBuf},
};

/// These name and describe something, or say what already happened. Everything else may only be read in `src/rules/`, so a new field is locked at first.
const HARMLESS: [&str; 32] = [
    "additions",
    "base",
    "body",
    "branch",
    "commit",
    "context",
    "created_at",
    "data",
    "deletions",
    "description",
    "filename",
    "full_name",
    "head",
    "html_url",
    "id",
    "labels",
    "login",
    "merged",
    "merged_at",
    "merged_by",
    "name",
    "number",
    "repo",
    "repository",
    "sha",
    "state",
    "status",
    "statuses",
    "target_url",
    "title",
    "updated_at",
    "user",
];

fn src() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("src")
}
/// Every field of Gitea's answers that the rules declare.
fn fields() -> BTreeSet<String> {
    let text = fs::read_to_string(src().join("rules/answers.rs")).unwrap();
    text.lines().filter_map(|l| Some(l.strip_prefix("    pub ")?.split_once(':')?.0.to_owned())).collect()
}
fn is_part_of_a_name(c: char) -> bool {
    c.is_alphanumeric() || c == '_'
}
/// Where `text` reads one of these fields: `x.draft`, or the name in Gitea's JSON. `x.draft()` is something else.
fn uses(text: &str, fields: &BTreeSet<String>) -> Vec<String> {
    let reads = |code: &str, field: &str| {
        code.match_indices(field).any(|(at, _)| {
            let (before, after) = (&code[..at], &code[at + field.len()..]);
            let of_something = before.strip_suffix('.').is_some_and(|b| b.ends_with(|c| is_part_of_a_name(c) || ")]?".contains(c)));
            of_something && !after.starts_with(|c| is_part_of_a_name(c) || c == '(') || before.ends_with('"') && after.starts_with('"')
        })
    };
    let code = text.lines().map(|l| l.split("//").next().unwrap_or_default()).enumerate();
    code.flat_map(|(i, code)| fields.iter().filter(move |f| reads(code, f)).map(move |f| format!("{}: {f}", i + 1))).collect()
}
fn files(folder: &Path) -> Vec<PathBuf> {
    let all = fs::read_dir(folder).unwrap().map(|f| f.unwrap().path());
    all.flat_map(|p| if p.is_dir() { files(&p) } else { vec![p] }).filter(|p| p.extension().is_some_and(|e| e == "rs")).collect()
}

#[test]
fn rules_only_in_their_folder() {
    let locked: BTreeSet<String> = fields().into_iter().filter(|f| !HARMLESS.contains(&f.as_str())).collect();
    for f in ["mergeable", "draft", "required_approvals", "protected_file_patterns", "user_can_merge", "dismissed", "permissions"] {
        assert!(locked.contains(f), "{f}");
    }
    let all: Vec<PathBuf> = files(&src()).into_iter().filter(|p| !p.starts_with(src().join("rules"))).collect();
    assert!(all.len() > 10);
    let found: Vec<String> = all.iter().flat_map(|p| uses(&fs::read_to_string(p).unwrap(), &locked).into_iter().map(|u| format!("{}:{u}", p.display()))).collect();
    assert!(found.is_empty(), "This decides something. It belongs in src/rules/, with a case in cases/:\n{}", found.join("\n"));
}

#[test]
fn notices_a_rule_elsewhere() {
    let fields = ["draft", "mergeable", "required_approvals"].map(String::from).into();
    for line in ["if pr.draft == Some(true) {", "pull()?.mergeable", r#"v["required_approvals"]"#] {
        assert_eq!(uses(line, &fields).len(), 1, "{line}");
    }
    for line in ["let draft = 1;", "// x.draft", "s.mergeable_repos", "x.draft()"] {
        assert!(uses(line, &fields).is_empty(), "{line}");
    }
}
