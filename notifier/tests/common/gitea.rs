//! A small Gitea with several repositories. Pages like the real one and names the total in the header.
#![allow(dead_code)]

use crate::net::{Reply, Request, reply};
use lgtm_notifier::date::Date;
use serde_json::{Value, json};
use std::collections::BTreeMap;

pub fn pull(n: i64) -> Value {
    json!({"number": n, "title": format!("fix: t{n}"), "body": null, "html_url": format!("https://git.test/{n}"), "created_at": "2026-12-20T10:00:00+01:00",
        "updated_at": "2026-12-20T10:00:00+01:00", "mergeable": true, "labels": null, "user": {"login": "a"},
        "head": {"sha": format!("s{n}"), "ref": "b"}, "base": {"ref": "main"}})
}
pub fn pulls(n: std::ops::RangeInclusive<i64>) -> Vec<Value> {
    n.map(pull).collect()
}
pub fn check(status: &str) -> Value {
    json!([{"id": 1, "context": "ci", "status": status, "description": null}])
}

/// Then the search goes by `updated_at` instead of `changed`.
#[derive(Clone, Copy)]
pub struct Clock {
    /// Gitea's own.
    pub now: Date,
    /// How far the clock of the proxy in front of it is ahead. The answers carry that one. In seconds, like the next one.
    pub ahead: f64,
    /// So long after a change the search finds it.
    pub late: f64,
}
impl Clock {
    fn finds(&self, p: &Value, since: Option<Date>) -> bool {
        let updated = Date::read(p["updated_at"].as_str().unwrap()).unwrap();
        updated.0 + self.late <= self.now.0 && since.is_none_or(|s| updated.0 >= s.0)
    }
}

#[derive(Clone)]
pub struct Repo {
    /// Stays when someone renames it. Zero: it gets one.
    pub id: i64,
    /// Otherwise it is missing in the list, and only what concerns the user shows up.
    pub is_own: bool,
    /// Whether everything in it concerns the user.
    pub concerns: bool,
    pub pulls: Vec<Value>,
    pub checks: Value,
    /// What the search for changes finds.
    pub changed: Vec<Value>,
    pub labels: Option<Vec<String>>,
    /// If the path ends like this, this comes back.
    pub broken: Vec<(&'static str, Reply)>,
}
pub fn repo(pulls: Vec<Value>) -> Repo {
    Repo { id: 0, is_own: true, concerns: false, pulls, checks: check("success"), changed: vec![], labels: None, broken: vec![] }
}

pub struct Gitea {
    pub repos: BTreeMap<String, Repo>,
    /// The account behind each token.
    pub tokens: BTreeMap<String, (i64, &'static str)>,
    pub scopes: Vec<&'static str>,
    /// The answer to everything.
    pub down: Option<Reply>,
    /// The server's clock.
    pub time: Option<&'static str>,
    pub clock: Option<Clock>,
}
impl Gitea {
    pub fn new(repos: impl IntoIterator<Item = (&'static str, Repo)>) -> Self {
        let mut g = Self {
            repos: BTreeMap::new(),
            tokens: BTreeMap::from([("good".into(), (5, "leo"))]),
            scopes: vec!["read:issue", "read:repository"],
            down: None,
            time: None,
            clock: None,
        };
        repos.into_iter().for_each(|(name, r)| g.add(name, r));
        g
    }
    pub fn add(&mut self, name: &str, r: Repo) {
        let id = if r.id == 0 { self.repos.values().map(|r| r.id).max().unwrap_or(0) + 1 } else { r.id };
        self.repos.insert(name.into(), Repo { id, ..r });
    }
    /// Under the old name there is nothing any more. The real one redirects there, which the notifier does not follow either.
    pub fn rename(&mut self, old: &str, new: &str) {
        let r = self.repos.remove(old).unwrap();
        self.repos.insert(new.into(), r);
    }
    pub fn repo(&mut self, name: &str) -> &mut Repo {
        self.repos.get_mut(name).unwrap()
    }

    pub fn answer(&self, r: &Request) -> Reply {
        let a = self.down.clone().unwrap_or_else(|| self.usual(r));
        if let Some(c) = self.clock {
            return a.with("Date", http(c.now + c.ahead));
        }
        self.time.map_or(a.clone(), |t| a.with("Date", t))
    }
    fn usual(&self, r: &Request) -> Reply {
        let token = r.header("Authorization").and_then(|a| a.strip_prefix("token "));
        let Some((id, login)) = token.and_then(|t| self.tokens.get(t)).filter(|_| r.method == "GET") else { return reply(401, "") };
        let path = r.path.strip_prefix("/api/v1/").unwrap();
        if path == "token" {
            return reply(200, json!({"id": 9, "scopes": self.scopes, "user": {"id": id, "login": login}}).to_string());
        }
        let path = path.strip_prefix("repos/").unwrap();
        match path {
            "search" => {
                // Without a number above zero, all repositories of the server would come back.
                assert_eq!(r.value("uid"), Some(id.to_string().as_str()));
                page(r, self.repos.iter().filter(|(_, r)| r.is_own).map(|(name, r)| json!({"id": r.id, "full_name": name})).collect(), |p| json!({"ok": true, "data": p}))
            }
            "issues/search" => self.search(r),
            _ => {
                let (name, rest) = path.match_indices('/').nth(1).map_or((path, ""), |(i, _)| (&path[..i], &path[i + 1..]));
                self.repos.get(name).map_or(reply(404, ""), |repo| repo.answer(r, rest))
            }
        }
    }
    fn search(&self, r: &Request) -> Reply {
        let only_changes = r.value("since").is_some();
        assert_eq!((r.value("type"), r.value("state")), (Some("pulls"), Some(if only_changes { "all" } else { "open" })));
        let owner = r.value("owner");
        assert!(owner.is_some() || r.query.iter().any(|(_, v)| v == "true"));
        let is_found = |name: &str, repo: &Repo| owner.map_or(repo.concerns && r.value("created").is_some(), |o| name.split('/').next().unwrap().eq_ignore_ascii_case(o));
        let mut hits = vec![];
        // Like the real one, it does not care about upper and lower case.
        for (name, repo) in self.repos.iter().filter(|(n, repo)| is_found(n, repo)) {
            let since = r.value("since").map(|s| Date::read(s).unwrap());
            let all = if only_changes && self.clock.is_none() { &repo.changed } else { &repo.pulls };
            for p in all.iter().filter(|p| self.clock.is_none_or(|c| c.finds(p, since))) {
                let id = repo.id * 1000 + p["number"].as_i64().unwrap();
                hits.push(
                    json!({"id": id, "number": p["number"], "repository": {"id": repo.id, "full_name": name}, "state": p.get("state").unwrap_or(&json!("open")), "updated_at": p["updated_at"]}),
                );
            }
        }
        page(r, hits, Value::Array)
    }
}
impl Repo {
    fn answer(&self, r: &Request, path: &str) -> Reply {
        if let Some((_, a)) = self.broken.iter().find(|(end, _)| r.path.ends_with(end)) {
            return a.clone();
        }
        match path.split('/').collect::<Vec<_>>()[..] {
            ["pulls"] => page(r, self.pulls.clone(), Value::Array),
            ["pulls", n] => self.pulls.iter().find(|p| p["number"].as_i64() == n.parse().ok()).map_or(reply(404, ""), |p| reply(200, p.to_string())),
            ["commits", _, "status"] => page(r, self.checks.as_array().unwrap().clone(), |p| json!({"state": "success", "statuses": p})),
            ["branch_protections"] => reply(200, json!([{"rule_name": "main", "enable_status_check": true, "status_check_contexts": ["ci"]}]).to_string()),
            ["labels"] => match &self.labels {
                Some(l) => page(r, l.iter().enumerate().map(|(i, name)| json!({"id": i + 1, "name": name})).collect(), Value::Array),
                None => reply(404, ""),
            },
            _ => reply(404, ""),
        }
    }
}
/// As in the header `Date`. Only for the days around the tests.
fn http(d: Date) -> String {
    let text = d.text();
    let (day, time) = (text[8..10].parse::<usize>().unwrap(), &text[11..19]);
    assert!(text.starts_with("2026-12-"), "{text}");
    // 2026-12-01 is a Tuesday.
    format!("{}, {day:02} Dec 2026 {time} GMT", ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"][day % 7])
}
fn page(r: &Request, all: Vec<Value>, envelope: impl Fn(Vec<Value>) -> Value) -> Reply {
    let number = |name| r.value(name).unwrap().parse::<usize>().unwrap();
    let part = all.iter().skip((number("page") - 1) * number("limit")).take(number("limit")).cloned().collect();
    reply(200, envelope(part).to_string()).with("X-Total-Count", all.len())
}
