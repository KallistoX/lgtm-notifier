//! Every case in `cases/`. The app passes the same ones, see `CaseTests.swift` there.

mod common;

use common::{Object, asked_to_find_them, differences, object, top};
use serde_json::Value;
use std::{collections::BTreeSet, fs};

/// Someone wants to see exactly this pull request. The notifier never does.
const ONLY_FOR_THE_APP: &str = "reading/asked-for.json";

#[test]
fn every_case() {
    let (mut wrong, mut files) = (vec![], 0);
    let mut folders: Vec<_> = fs::read_dir(top().join("cases")).unwrap().map(|f| f.unwrap().path()).filter(|f| f.is_dir()).collect();
    folders.sort();
    for folder in folders {
        let mut all: Vec<_> = fs::read_dir(&folder).unwrap().map(|f| f.unwrap().path()).collect();
        all.sort();
        for path in all.into_iter().filter(|p| !p.ends_with(ONLY_FOR_THE_APP)) {
            let v: Value = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
            let file = object(&v, "the file", &["about", "common", "cases"]);
            let (nothing, cases) = (Object::new(), file["cases"].as_array().unwrap());
            let common = file.get("common").map_or(&nothing, |c| c.as_object().unwrap());
            let names: BTreeSet<&str> = cases.iter().map(|c| c["name"].as_str().unwrap()).collect();
            let name = format!("{}/{}", folder.file_name().unwrap().display(), path.file_name().unwrap().display());
            assert!(!cases.is_empty() && names.len() == cases.len(), "{name}: no cases, or two with the same name");
            for c in cases {
                wrong.extend(differences(c.as_object().unwrap(), common).into_iter().map(|d| format!("cases/{name}, {}: {d}", c["name"])));
            }
            // At the beginning of a line, whatever the test runner has written before.
            println!("\nCASES {name} {}", cases.len());
            files += 1;
        }
    }
    assert!(wrong.is_empty(), "\n{}", wrong.join("\n"));
    assert!(files >= 15);
}

/// The invented pull requests in the comparison do not contain what is only needed to find them. So these fields have to be in a case.
#[test]
fn every_field_to_find_them_has_a_case() {
    fn collect(v: &Value, known: &mut BTreeSet<String>) {
        match v {
            Value::Array(a) => a.iter().for_each(|v| collect(v, known)),
            Value::Object(o) => o.iter().filter(|(_, v)| !v.is_null()).for_each(|(k, v)| {
                known.insert(k.clone());
                collect(v, known);
            }),
            _ => {}
        }
    }
    let mut known = BTreeSet::new();
    for path in fs::read_dir(top().join("cases/reading")).unwrap().map(|f| f.unwrap().path()).filter(|p| !p.ends_with(ONLY_FOR_THE_APP)) {
        collect(&serde_json::from_slice(&fs::read(path).unwrap()).unwrap(), &mut known);
    }
    let asked = asked_to_find_them();
    assert!(asked.is_superset(&["hit.repository.full_name", "repos.data.permissions.push", "status.statuses"].map(String::from).into()));
    // The checks themselves are part of the comparison.
    let unknown: Vec<&String> = asked.iter().filter(|f| !f.starts_with("status.statuses.") && !known.contains(f.rsplit('.').next().unwrap())).collect();
    assert!(unknown.is_empty(), "The loading asks for {unknown:?}, and no case in cases/reading has them");
}
