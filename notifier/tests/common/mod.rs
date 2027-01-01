//! Answers a case from `cases/` like `CaseFile` in Swift. The format is described in `cases/README.md`.
#![allow(dead_code, reason = "every test uses another part of it")]

use lgtm_notifier::{
    date::Date,
    gitea::encoded_path,
    http::Failure,
    kept::Kept,
    memory::NotificationState,
    message::Checks,
    rules::{
        answers::{Branch, BranchProtection, ChangedFile, Check, CombinedStatus, Hit, PullRequest, RepoAnswer, Review},
        loading::{LoadError, Look, Reply, Source},
        notifying::{Due, Outcome, Overview},
        pull::{Pull, Step},
        titles,
    },
    settings::Choice,
    state::{Catalog, CatalogEntry},
};
use serde::de::{
    DeserializeOwned, Deserializer, IntoDeserializer, Visitor,
    value::{MapDeserializer, SeqDeserializer},
};
use serde_json::{Map, Value, json};
use std::{cell::RefCell, collections::BTreeSet, path::PathBuf, sync::Mutex};

pub type Object = Map<String, Value>;

/// The top folder of the repository.
pub fn top() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("..")
}

/// A field nobody knows would never be noticed: it just is not there then.
pub fn object<'a>(v: &'a Value, what: &str, known: &[&str]) -> &'a Object {
    let o = v.as_object().unwrap_or_else(|| panic!("{what} is not an object"));
    if let Some(k) = o.keys().find(|k| !known.contains(&k.as_str())) {
        panic!("{what} has an unknown field {k}");
    }
    o
}
/// What is in `new` counts, and `null` takes something back.
fn merged(old: &Object, new: &Object) -> Object {
    old.iter().chain(new).map(|(k, v)| (k.clone(), v.clone())).collect::<Object>().into_iter().filter(|(_, v)| !v.is_null()).collect()
}
fn names(v: Option<&Value>) -> BTreeSet<String> {
    v.map(|v| serde_json::from_value(v.clone()).expect("a list of names")).unwrap_or_default()
}

/// What came out differently in the cases of one kind, one line each.
pub fn differences(c: &Object, common: &Object) -> Vec<String> {
    let c = merged(common, c);
    match (c.contains_key("looks"), c.contains_key("pull")) {
        (false, _) => compare(rules(&c), &c["expect"]),
        (true, true) => notifying(&c),
        (true, false) => reading(&c),
    }
}

// The rules

fn rules(c: &Object) -> Value {
    let known = ["name", "pull", "change", "checks", "files", "rules", "branch", "reviews", "automatic", "now", "stillChecking", "expect", "app"];
    object(&Value::Object(c.clone()), "the case", &known);
    pull(c, "a/b").map_or(json!({"unreadable": true}), |v| answer(&v, &names(c.get("automatic"))))
}
/// What counts in the end.
fn answer(v: &Pull, automatic: &BTreeSet<String>) -> Value {
    let step = match v.step() {
        Some(Step::Merge) => "merge",
        Some(Step::Protected) => "protected",
        None => "none",
    };
    let checks = match titles::checks(v) {
        Some(Checks::None) => "none".into(),
        Some(Checks::Green) => "green".into(),
        Some(Checks::AllSkipped) => "skipped".into(),
        Some(Checks::Failed(name)) => format!("{name} failed"),
        Some(Checks::SeveralFailed(n)) => format!("{n} failed"),
        None => "not mentioned".into(),
    };
    let unknown: Vec<&str> = [("rules", v.protection_unknown()), ("files", v.files_unknown())].into_iter().filter(|u| u.1).map(|u| u.0).collect();
    json!({"step": step, "ready": v.is_ready(), "red": v.is_red(), "automatic": v.merges_automatically(automatic),
        "unknown": unknown, "title": titles::title(v), "checks": checks})
}

/// `None`: One of Gitea's answers cannot be read.
fn pull(c: &Object, repo: &str) -> Option<Pull> {
    // As text and not as a value, because that is how it comes from Gitea.
    fn read<T: DeserializeOwned>(v: &Value) -> Option<T> {
        serde_json::from_str(&v.to_string()).ok()
    }
    fn list<T: DeserializeOwned>(v: Option<&Value>) -> Option<Vec<T>> {
        v.map_or(Some(vec![]), read)
    }
    let mut raw = c.get("pull").and_then(Value::as_object).cloned().unwrap_or_default();
    raw.extend(c.get("change").and_then(Value::as_object).cloned().unwrap_or_default());
    let pr: PullRequest = read(&Value::Object(raw))?;
    let branch: Option<Branch> = match c.get("branch") {
        Some(b) => Some(read(b)?),
        None => None,
    };
    // Without rules and without a branch it is not known what applies.
    let protection = match c.get("rules") {
        Some(r) => Some(BranchProtection::for_branch(&read::<Vec<_>>(r)?, &pr.base.branch, || branch.ok_or("asks for the branch, and the case has none")).unwrap()),
        None => branch.map(BranchProtection::from),
    };
    let (checks, files, reviews) = (list::<Check>(c.get("checks"))?, list::<ChangedFile>(c.get("files"))?, list::<Review>(c.get("reviews"))?);
    Some(Pull::new(repo.to_owned(), pr, checks, &files, protection, &reviews))
}

// When to notify

/// One look after the other. In between, the state gets stored and read again like after a restart.
fn notifying(c: &Object) -> Vec<String> {
    object(&Value::Object(c.clone()), "the case", &["name", "bodies", "pull", "rules", "settings", "looks"]);
    let catalog = Catalog { reasons: vec![CatalogEntry { key: "ready".into(), name: String::new(), on_by_default: true }], labels: vec![] };
    let settings = |v: &Value| Choice::read(v).expect("settings");
    let (mut state, mut choice) = (NotificationState::default(), settings(c.get("settings").unwrap_or(&json!({}))));
    // 2026-12-23, 12:00 UTC
    let mut now = Date::from_unix(1_798_027_200.0);
    let (mut open, mut found): (Vec<Due>, Vec<String>) = (vec![], vec![]);
    for (i, look) in c["looks"].as_array().expect("looks").iter().enumerate() {
        let known = ["after", "pulls", "settings", "off", "notLoaded", "leftOut", "onRequest", "closed", "completeRepos", "mergeableRepos", "answer", "earlier", "expect"];
        let look = object(look, "the look", &known);
        now.0 += look.get("after").map_or(60.0, |a| a.as_f64().expect("seconds"));
        if let Some(s) = look.get("settings") {
            choice = settings(s);
        }
        let complete_repos = look.get("completeRepos").map_or_else(|| BTreeSet::from(["a/b".into()]), |r| names(Some(r)));
        let overview = Overview {
            pulls: look.get("pulls").and_then(Value::as_array).into_iter().flatten().map(|p| one_of(c, p)).collect(),
            not_loaded: names(look.get("notLoaded")),
            left_out: names(look.get("leftOut")),
            on_request: names(look.get("onRequest")),
            closed: names(look.get("closed")),
            mergeable_repos: look.get("mergeableRepos").map_or_else(|| complete_repos.clone(), |r| names(Some(r))),
            complete_repos,
        };
        let mut outcome = Outcome::default();
        if look.get("off") == Some(&json!(true)) {
            state.mute();
        } else {
            outcome = state.compare(&overview, &choice, &catalog, now);
        }
        for (key, usual, list) in [("earlier", "none", &open), ("answer", "accepted", &outcome.due)] {
            match look.get(key).map_or(usual, |a| a.as_str().expect("a word")) {
                "accepted" => list.iter().for_each(|d| state.accepted(d)),
                "dropped" => list.iter().for_each(|d| state.dropped(d)),
                "none" => {}
                word => panic!("{key} is {word}"),
            }
        }
        if look.get("answer") == Some(&json!("none")) {
            open.extend(outcome.due.clone());
        }
        state = serde_json::from_slice(&serde_json::to_vec(&state).unwrap()).unwrap();
        let mut due: Vec<String> = outcome.due.iter().map(|d| format!("{}{} {}", if d.is_new { "new and " } else { "" }, d.reason.key(), d.id)).collect();
        due.sort();
        let mut result = json!({"due": due, "remembered": state.pulls.keys().collect::<Vec<_>>()});
        if let Some(t) = outcome.look_again {
            result["lookAgain"] = json!(t.0 - now.0);
        }
        let mut expected = look["expect"].clone();
        // Read into the same form, because Swift writes its sets in any order.
        if let Some(m) = expected.as_object_mut().unwrap().remove("memory") {
            let m: NotificationState = serde_json::from_value(m).expect("memory");
            if m != state {
                found.push(format!("look {}: remembers {} instead of {}", i + 1, json!(state), json!(m)));
            }
        }
        found.extend(compare(result, &expected).into_iter().map(|d| format!("look {}: {d}", i + 1)));
    }
    found
}
/// "@name" stands for an entry in `bodies`, and an object with "@": "name" for a changed one.
fn one_of(c: &Object, p: &Value) -> Pull {
    let body = |name: &str| c["bodies"][name].as_object().unwrap_or_else(|| panic!("no body is called {name}")).clone();
    let own = match p {
        Value::String(s) => body(s.strip_prefix('@').expect("@name")),
        p => {
            let mut p = p.as_object().expect("a pull request").clone();
            let mut base = p.remove("@").map(|n| body(n.as_str().unwrap())).unwrap_or_default();
            base.extend(p);
            base
        }
    };
    let own = Value::Object(own);
    let own = object(&own, "a pull request", &["repo", "change", "checks", "files", "rules", "branch", "reviews"]);
    let all = json!({"pull": c["pull"], "rules": c.get("rules").unwrap_or(&json!([]))});
    pull(&merged(all.as_object().unwrap(), own), own.get("repo").map_or("a/b", |r| r.as_str().unwrap())).expect("readable")
}

// The reading

struct Answer {
    request: String,
    reply: Result<(Vec<u8>, Option<usize>), LoadError>,
    time: Date,
    always: bool,
    optional: bool,
}
/// Hands out the prepared answers, each one once, and remembers what was asked in vain.
#[derive(Default)]
struct Prepared(Mutex<(Vec<Answer>, Vec<String>)>);
impl Source for Prepared {
    fn get(&self, path: &str, query: &[(&str, &str)]) -> Result<Reply, LoadError> {
        let mut query: Vec<String> = query.iter().map(|(k, v)| format!("{k}={v}")).filter(|q| q != "limit=50" && q != "page=1").collect();
        query.sort();
        let name = format!("{}{}{}", encoded_path(path), if query.is_empty() { "" } else { "?" }, query.join("&"));
        let (answers, unknown) = &mut *self.0.lock().unwrap();
        let Some(i) = answers.iter().position(|a| a.request == name || a.always && name.starts_with(&a.request)) else {
            unknown.push(name);
            return Err(LoadError::Network(Failure::Unreachable("no answer")));
        };
        let (reply, time) = (answers[i].reply.clone(), Some(answers[i].time));
        if !answers[i].always {
            answers.remove(i);
        }
        reply.map(|(body, total)| Reply { body, total, time })
    }
    fn wait(&self) {}
}

fn prepared(a: &Value, bodies: &Value, optional: bool) -> Answer {
    let a = object(a, "an answer", &["get", "status", "total", "date", "body", "text", "failure", "always"]);
    let text = |k: &str| a.get(k).map(|v| v.as_str().expect("text"));
    let (mut body, mut total) = (text("text").unwrap_or_default().as_bytes().to_vec(), None);
    if let Some(b) = a.get("body") {
        let b = filled(b, bodies);
        // Like Gitea, unless the case says something else. `null`: no total.
        total = b.as_array().or_else(|| b.as_object()?.values().find_map(Value::as_array)).map(Vec::len);
        body = serde_json::to_vec(&b).unwrap();
    }
    if let Some(t) = a.get("total") {
        total = t.as_u64().map(|t| t as usize);
    }
    let reply = match a.get("status").map_or(200, |s| s.as_u64().expect("a number")) {
        _ if a.get("failure") == Some(&json!(true)) => Err(LoadError::Network(Failure::Unreachable("prepared"))),
        200 => Ok((body, total)),
        code => Err(LoadError::Http(code as u16)),
    };
    let time = Date::read_http(text("date").unwrap_or("Sat, 26 Dec 2026 12:00:00 GMT")).expect("a date");
    Answer { request: text("get").expect("get").to_owned(), reply, time, always: a.get("always") == Some(&json!(true)), optional }
}
/// "@name" stands for an entry in `bodies`, and an object with "@": "name" for a changed one.
fn filled(b: &Value, bodies: &Value) -> Value {
    let entry = |name: &str| filled(bodies.get(name).unwrap_or_else(|| panic!("no body is called {name}")), bodies);
    match b {
        Value::String(s) => s.strip_prefix('@').map_or_else(|| b.clone(), entry),
        Value::Array(a) => a.iter().map(|v| filled(v, bodies)).collect(),
        Value::Object(o) => {
            let mut result = o.get("@").map(|n| entry(n.as_str().unwrap()).as_object().unwrap().clone()).unwrap_or_default();
            result.extend(o.iter().filter(|(k, _)| *k != "@").map(|(k, v)| (k.clone(), filled(v, bodies))));
            Value::Object(result)
        }
        b => b.clone(),
    }
}

fn reading(c: &Object) -> Vec<String> {
    object(&Value::Object(c.clone()), "the case", &["name", "bodies", "usual", "account", "levels", "frugal", "looks"]);
    let (nothing, none) = (json!({}), vec![]);
    let bodies = c.get("bodies").unwrap_or(&nothing);
    let choice = Choice::read(&json!({"repoLevels": c.get("levels").unwrap_or(&nothing)})).unwrap();
    assert_eq!(choice.repo_levels.len(), c.get("levels").map_or(0, |l| l.as_object().unwrap().len()), "unknown level");
    // The notifier always keeps what cannot have changed, but not for hours. The app loads everything every time.
    let pause = if c.get("frugal") == Some(&json!(true)) { 60.0 } else { 7200.0 };
    let (kept, source, mut now, mut found) = (Kept::default(), Prepared::default(), Date(0.0), vec![]);
    for (i, look) in c["looks"].as_array().expect("looks").iter().enumerate() {
        let look = object(look, "the look", &["answers", "expect"]);
        let mut answers: Vec<Answer> = look["answers"].as_array().expect("answers").iter().map(|a| prepared(a, bodies, false)).collect();
        let named: BTreeSet<String> = answers.iter().map(|a| a.request.clone()).collect();
        answers.extend(c.get("usual").map_or(&none, |u| u.as_array().unwrap()).iter().map(|a| prepared(a, bodies, true)).filter(|a| !named.contains(&a.request)));
        *source.0.lock().unwrap() = (answers, vec![]);
        now.0 += pause;
        let account = c.get("account").map_or(7, |a| a.as_i64().unwrap());
        let result = match (Look { source: &source, kept: &kept, account, now }).load(&choice) {
            Ok(o) => {
                let pulls: Object = o.pulls.iter().map(|p| (p.id(), answer(p, &BTreeSet::new()))).collect();
                json!({"pulls": pulls, "notLoaded": o.not_loaded, "leftOut": o.left_out, "onRequest": o.on_request, "closed": o.closed,
                    "completeRepos": o.complete_repos, "mergeableRepos": o.mergeable_repos})
            }
            Err(e) => json!({"error": match e {
                LoadError::Http(code) => format!("http {code}"),
                LoadError::Network(_) => "network".into(),
                LoadError::TooLarge => "tooLarge".into(),
                LoadError::Incomplete => "incomplete".into(),
                LoadError::Unreadable => "unreadable".into(),
                LoadError::NoAccount => "signInAgain".into(),
            }}),
        };
        let mut expected = look["expect"].clone();
        // Only the app lists them.
        expected.as_object_mut().unwrap().remove("readOnlyRepos");
        let mut lines = compare(result, &expected);
        let (answers, unknown) = std::mem::take(&mut *source.0.lock().unwrap());
        lines.extend(unknown.iter().map(|u| format!("asked for {u}, and the case has no answer")));
        lines.extend(answers.iter().filter(|a| !a.always && !a.optional).map(|a| format!("did not ask for {}", a.request)));
        found.extend(lines.into_iter().map(|l| format!("look {}: {l}", i + 1)));
    }
    found
}

// Comparing

/// Names what is expected and different. What may be left out in `expected` has a usual value here, so that nothing goes unnoticed.
fn compare(found: Value, expected: &Value) -> Vec<String> {
    let expected_whole = expected;
    let mut wanted = json!({});
    if found.get("step").is_some() {
        wanted = json!({"step": "merge", "red": false, "ready": expected.get("step") != Some(&json!("none")), "automatic": false, "unknown": []});
    }
    for key in ["due", "notLoaded", "leftOut", "onRequest", "closed"].into_iter().filter(|k| found.get(*k).is_some()) {
        wanted[key] = json!([]);
    }
    if let Some(pulls) = found.get("pulls").and_then(Value::as_object) {
        let (nothing, mut lines) = (Object::new(), vec![]);
        let expected = expected.get("pulls").map_or(&nothing, |p| p.as_object().expect("pulls"));
        for id in pulls.keys().chain(expected.keys()).collect::<BTreeSet<_>>() {
            match (pulls.get(id), expected.get(id)) {
                (Some(p), Some(e)) => lines.extend(compare(p.clone(), e).into_iter().map(|d| format!("{id}: {d}"))),
                (Some(_), None) => lines.push(format!("{id} is there, but should not be")),
                (None, _) => lines.push(format!("{id} is missing")),
            }
        }
        let rest = |v: &Value| Value::Object(v.as_object().expect("expect").iter().filter(|(k, _)| *k != "pulls").map(|(k, v)| (k.clone(), v.clone())).collect());
        lines.extend(compare(rest(&found), &rest(expected_whole)));
        return lines;
    }
    let (found, wanted) = (found.as_object().unwrap(), wanted.as_object_mut().unwrap());
    // Not compared, unless the case says something about it.
    for key in ["title", "checks", "remembered"] {
        wanted.extend(found.get(key).map(|v| (key.to_owned(), v.clone())));
    }
    wanted.extend(expected.as_object().expect("expect").clone());
    let keys: BTreeSet<&String> = found.keys().chain(wanted.keys()).collect();
    let text = |v: Option<&Value>| v.map_or("nothing".into(), Value::to_string);
    let same = |a: Option<&Value>, b: Option<&Value>| a == b || a.zip(b).is_some_and(|(a, b)| a.is_number() && a.as_f64() == b.as_f64());
    keys.into_iter().filter(|&k| !same(found.get(k), wanted.get(k))).map(|k| format!("{k} is {} instead of {}", text(found.get(k)), text(wanted.get(k)))).collect()
}

// Which fields the rules read

/// What the code really asks for while it reads an answer, whether it is there or not.
pub fn asked() -> BTreeSet<String> {
    let log = RefCell::default();
    let pull = json!({"number": 1, "title": "", "html_url": "x", "created_at": "2026-12-22T12:00:00Z", "updated_at": "2026-12-22T12:00:00Z", "labels": [{"name": "x"}], "merged_by": {"login": "x"},
        "user": {"login": "x"}, "head": {"sha": "", "ref": ""}, "base": {"ref": "", "sha": "", "repo": {"full_name": "a/b"}}});
    ask::<PullRequest>("pull", pull, &log);
    ask::<Check>("checks", json!({"id": 1, "context": "ci", "status": "success"}), &log);
    ask::<ChangedFile>("files", json!({"filename": "a", "status": "changed", "additions": 1, "deletions": 1}), &log);
    ask::<Review>("reviews", json!({"id": 1, "state": "APPROVED"}), &log);
    ask::<BranchProtection>("rules", json!({}), &log);
    ask::<Branch>("branch", json!({"protected": true, "required_approvals": 1, "enable_status_check": true, "user_can_merge": true, "commit": {"id": "b"}}), &log);
    log.into_inner()
}

/// The same for what is only needed to find them.
pub fn asked_to_find_them() -> BTreeSet<String> {
    let log = RefCell::default();
    ask::<Hit>("hit", json!({"id": 1, "number": 1, "repository": {"full_name": "a/b"}}), &log);
    ask::<RepoAnswer>("repos", json!({"data": [{"id": 1, "full_name": "a/b", "permissions": {}}]}), &log);
    ask::<CombinedStatus>("status", json!({"statuses": [{"id": 1, "context": "ci", "status": "success"}]}), &log);
    log.into_inner()
}
fn ask<T: DeserializeOwned>(root: &str, sample: Value, log: &RefCell<BTreeSet<String>>) {
    T::deserialize(Recorder { v: &sample, path: root.into(), log }).unwrap();
}

type Problem = serde::de::value::Error;
/// Reads like `serde_json` and writes down the names of the fields.
struct Recorder<'a> {
    v: &'a Value,
    path: String,
    log: &'a RefCell<BTreeSet<String>>,
}
impl<'de> Deserializer<'de> for Recorder<'_> {
    type Error = Problem;
    fn deserialize_struct<V: Visitor<'de>>(self, _: &'static str, fields: &'static [&'static str], visitor: V) -> Result<V::Value, Problem> {
        self.log.borrow_mut().extend(fields.iter().map(|f| format!("{}.{f}", self.path)));
        self.deserialize_any(visitor)
    }
    fn deserialize_option<V: Visitor<'de>>(self, visitor: V) -> Result<V::Value, Problem> {
        if self.v.is_null() { visitor.visit_none() } else { visitor.visit_some(self) }
    }
    fn deserialize_any<V: Visitor<'de>>(self, visitor: V) -> Result<V::Value, Problem> {
        let inner = |v, path| Recorder { v, path, log: self.log };
        match self.v {
            Value::Null => visitor.visit_unit(),
            Value::Bool(b) => visitor.visit_bool(*b),
            Value::Number(n) => visitor.visit_i64(n.as_i64().expect("a whole number in the sample")),
            Value::String(s) => visitor.visit_string(s.clone()),
            Value::Array(a) => visitor.visit_seq(SeqDeserializer::new(a.iter().map(|v| inner(v, self.path.clone())))),
            Value::Object(o) => visitor.visit_map(MapDeserializer::new(o.iter().map(|(k, v)| (k.clone(), inner(v, format!("{}.{k}", self.path)))))),
        }
    }
    serde::forward_to_deserialize_any! {
        bool i8 i16 i32 i64 u8 u16 u32 u64 f32 f64 char str string bytes byte_buf unit unit_struct newtype_struct seq tuple tuple_struct map enum identifier ignored_any
    }
}
impl IntoDeserializer<'_, Problem> for Recorder<'_> {
    type Deserializer = Self;
    fn into_deserializer(self) -> Self {
        self
    }
}
