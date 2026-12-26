//! Swift has decided about thousands of invented pull requests, see `ComparisonTests.swift`. Here the same has to come out.
//!
//! Needs the file that Swift wrote, in COMPARISON_FILE: `tools/drift-check/compare.sh`.

mod common;

use common::{Object, asked, differences};
use lgtm_notifier::{json::loses_nothing, settings::Settings};
use serde_json::Value;
use std::{
    collections::{BTreeMap, BTreeSet},
    env, fs, thread,
};

#[derive(Default)]
struct Result {
    pulls: usize,
    sequences: usize,
    settings: usize,
    /// Pull requests, sequences, settings.
    different: [Vec<String>; 3],
    fields: BTreeMap<String, usize>,
}

#[test]
#[ignore = "needs the file that Swift wrote"]
fn decides_like_swift() {
    let text = fs::read_to_string(env::var("COMPARISON_FILE").expect("COMPARISON_FILE")).unwrap();
    let lines: Vec<&str> = text.lines().collect();
    let part = lines.len().div_ceil(thread::available_parallelism().map_or(4, usize::from));
    let results: Vec<Result> = thread::scope(|s| {
        let all: Vec<_> = lines.chunks(part).map(|c| s.spawn(|| compare(c))).collect();
        all.into_iter().map(|t| t.join().unwrap()).collect()
    });

    let mut all = Result::default();
    for r in results {
        all.pulls += r.pulls;
        all.sequences += r.sequences;
        all.settings += r.settings;
        all.different.iter_mut().zip(r.different).for_each(|(a, b)| a.extend(b));
        r.fields.into_iter().for_each(|(k, n)| *all.fields.entry(k).or_default() += n);
    }
    let n: usize = all.different.iter().map(Vec::len).sum();
    println!("\nCOMPARED {} pull requests, {} sequences, {} settings: {n} different", all.pulls, all.sequences, all.settings);
    // The shortest ones are the easiest to understand.
    all.different.iter_mut().for_each(|d| d.sort_by_key(String::len));
    let examples: Vec<&str> = all.different.iter().flat_map(|d| d.iter().take(2)).map(String::as_str).collect();
    assert!(n == 0, "Swift and Rust decide differently. These belong into cases/, with what is right:\n\n{}", examples.join("\n\n"));
    assert!(all.pulls >= 5000 && all.sequences >= all.pulls / 20 && all.settings >= 100);
    // As often as this, every field that is asked for has to be there.
    let enough = all.pulls / 200;
    let unknown: BTreeSet<String> = asked().into_iter().filter(|f| all.fields.get(f).copied().unwrap_or(0) < enough).collect();
    assert!(unknown.is_empty(), "The rules ask for {unknown:?}, and the invented answers do not have it. That belongs in Inventor.swift");
}

fn compare(lines: &[&str]) -> Result {
    let mut r = Result::default();
    for line in lines {
        let v: Value = serde_json::from_str(line).unwrap();
        let c = v.as_object().unwrap();
        if let Some(s) = c.get("settings").filter(|_| c.len() == 1) {
            r.settings += 1;
            let read = Settings::read(s.to_string().as_bytes()).expect("readable settings");
            if read.misunderstood || !loses_nothing(&serde_json::to_value(&read).unwrap(), s) {
                r.different[2].push(format!("The app knows something in the settings that is not known here: {s}"));
            }
            continue;
        }
        let is_sequence = c.contains_key("looks");
        if is_sequence {
            r.sequences += 1;
        } else {
            r.pulls += 1;
            for root in ["pull", "checks", "files", "reviews", "rules", "branch"] {
                c.get(root).into_iter().for_each(|v| present(v, root, &mut r.fields));
            }
        }
        let found = differences(c, &Object::new());
        if !found.is_empty() {
            r.different[usize::from(is_sequence)].push(format!("{}\n{line}", found.join("\n")));
        }
    }
    r
}

/// "pull.head.sha"
fn present(v: &Value, path: &str, found: &mut BTreeMap<String, usize>) {
    match v {
        Value::Array(a) => a.iter().for_each(|v| present(v, path, found)),
        Value::Object(o) => o.iter().filter(|(_, v)| !v.is_null()).for_each(|(k, v)| {
            let path = format!("{path}.{k}");
            present(v, &path, found);
            *found.entry(path).or_default() += 1;
        }),
        _ => {}
    }
}

#[test]
fn notices_what_is_asked() {
    let asked = asked();
    for f in ["pull.mergeable", "pull.base.repo.full_name", "pull.labels.name", "pull.created_at", "pull.html_url", "branch.commit.id", "rules.required_approvals", "reviews.stale"]
    {
        assert!(asked.contains(f), "{f} is missing in {asked:?}");
    }
    assert!(asked.len() > 40);
}
