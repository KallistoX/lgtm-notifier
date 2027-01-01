//! Reads from Gitea with a token that someone created there. For reading only: there is deliberately no way here to send anything but GET.

use crate::{
    authorities::Authorities,
    date::Date,
    http::{Answer, Client, Failure},
    kept::Kept,
    parallel::{AT_ONCE, gather},
    renamed::{Meant, Names},
    rules::{
        loading::{Entry, LoadError, Look, Reply, Source},
        notifying::Overview,
    },
    settings::Choice,
};
use serde::Deserialize;
use std::{
    collections::{BTreeMap, BTreeSet},
    sync::{Condvar, Mutex, MutexGuard},
    thread,
    time::Duration,
};

/// Why the notifier refuses to work with a token.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum AccessError {
    /// Not a usable address.
    InvalidAddress,
    /// Gitea does not know the token (any more).
    Rejected,
    /// It may do more than read repositories and issues, lacks one of the two, or sees public repositories only.
    TooManyScopes,
    MissingScopes,
    PublicOnly,
    /// Before 1.27 Gitea does not say what a token may do.
    TooOld(String),
    NotGitea,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum GiteaError {
    Access(AccessError),
    Load(LoadError),
}
impl From<AccessError> for GiteaError {
    fn from(e: AccessError) -> Self {
        Self::Access(e)
    }
}
impl From<LoadError> for GiteaError {
    fn from(e: LoadError) -> Self {
        Self::Load(e)
    }
}

/// The server asked for a break or does not answer.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Pause {
    /// For how many seconds, if it says so.
    pub after: Option<i64>,
}
/// `Retry-After` holds seconds or a point in time.
fn seconds(header: &str, now: Date) -> Option<i64> {
    let header = header.trim();
    header.parse().ok().or_else(|| Date::read_http(header).map(|d| (d.0 - now.0).ceil() as i64)).map(|n: i64| n.max(0))
}

/// Whose token it is.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Account {
    pub id: i64,
    pub name: String,
}

/// What happened during one look.
#[derive(Default)]
struct Events {
    pause: Option<Pause>,
    /// After 429 this look asks for nothing else.
    is_stopped: bool,
    /// Gitea said at least once that the token lacks a scope.
    lacks_scope: bool,
}
impl Events {
    fn slow_down(&mut self, after: Option<i64>) {
        self.pause = Some(Pause { after: after.max(self.pause.and_then(|p| p.after)) });
    }
}

/// What every repository is called, from all answers so far. The latest one counts.
#[derive(Default)]
struct Seen {
    names: Names,
    /// One of them had another name before.
    is_renamed: bool,
}
impl Seen {
    fn add(&mut self, new: Names) {
        let taken: BTreeSet<&String> = new.values().collect();
        // Another one has the name now. What that one is called instead, a later answer says.
        self.names.retain(|number, name| new.contains_key(number) || !taken.contains(name));
        self.is_renamed |= new.iter().any(|(number, name)| self.names.get(number).is_some_and(|old| old != name));
        self.names.extend(new);
    }
}
/// The repositories in an answer. Only the list of them and the search for pull requests say their numbers.
fn repos_in(path: &str, body: &[u8]) -> Names {
    #[derive(Deserialize)]
    struct Repo {
        id: Option<i64>,
        full_name: String,
    }
    #[derive(Deserialize)]
    struct List {
        data: Option<Vec<Repo>>,
    }
    #[derive(Deserialize)]
    struct Hit {
        repository: Repo,
    }
    let repos: Option<Vec<Repo>> = match path {
        "search" => serde_json::from_slice::<List>(body).ok().and_then(|l| l.data),
        "issues/search" => serde_json::from_slice::<Option<Vec<Hit>>>(body).ok().flatten().map(|hits| hits.into_iter().map(|h| h.repository).collect()),
        _ => None,
    };
    repos.into_iter().flatten().filter_map(|r| Some((r.id?, r.full_name))).collect::<BTreeMap<_, _>>()
}

struct Connection {
    client: Client,
    /// The whole header.
    authorization: String,
    recheck: Duration,
    events: Mutex<Events>,
    seen: Mutex<Seen>,
    /// How many requests are on their way.
    running: Mutex<usize>,
    is_free: Condvar,
}

impl Connection {
    fn events(&self) -> MutexGuard<'_, Events> {
        self.events.lock().expect("no panic")
    }
    fn seen(&self) -> MutexGuard<'_, Seen> {
        self.seen.lock().expect("no panic")
    }
    /// `path` is below `/api/v1/`.
    fn ask(&self, path: &str) -> Result<Answer, Failure> {
        let a = self.client.get(&format!("/api/v1/{path}"), &[("Authorization", &self.authorization)])?;
        // Other errors from 500 up can be the fault of a single pull request and do not slow everything down.
        if [429, 503].contains(&a.status) {
            let mut e = self.events();
            e.slow_down(a.header("Retry-After").and_then(|h| seconds(h, Date::now())));
            e.is_stopped |= a.status == 429;
        }
        Ok(a)
    }
    fn answer(&self, path: &str) -> Result<Answer, LoadError> {
        if self.events().is_stopped {
            return Err(LoadError::Http(429));
        }
        let a = self.ask(path).map_err(|e| {
            if e == Failure::TooLarge {
                return LoadError::TooLarge;
            }
            self.events().slow_down(None);
            LoadError::Network(e)
        })?;
        if a.status == 403 && lacks_scope(&a.body) {
            self.events().lacks_scope = true;
        }
        if a.status == 200 { Ok(a) } else { Err(LoadError::Http(a.status)) }
    }
}
impl Source for Connection {
    fn get(&self, path: &str, query: &[(&str, &str)]) -> Result<Reply, LoadError> {
        let query: Vec<String> = query.iter().map(|(k, v)| format!("{k}={}", encoded(v, b":,"))).collect();
        let address = format!("repos/{}{}{}", encoded_path(path), if query.is_empty() { "" } else { "?" }, query.join("&"));
        let mut running = self.is_free.wait_while(self.running.lock().expect("no panic"), |n| *n >= AT_ONCE).expect("no panic");
        *running += 1;
        drop(running);
        let a = self.answer(&address);
        *self.running.lock().expect("no panic") -= 1;
        self.is_free.notify_one();
        let a = a?;
        self.seen().add(repos_in(path, &a.body));
        let number = a.header("X-Total-Count").and_then(|h| h.parse().ok());
        Ok(Reply { total: number, time: a.header("Date").and_then(Date::read_http), body: a.body })
    }
    fn wait(&self) {
        thread::sleep(self.recheck);
    }
}

/// Everything that means something in an address, or is not allowed there. Branches can be called almost anything.
fn encoded(s: &str, allowed: &[u8]) -> String {
    s.bytes().fold(String::new(), |out, b| {
        if b.is_ascii_alphanumeric() || b"-._~".contains(&b) || allowed.contains(&b) { out + (b as char).encode_utf8(&mut [0; 4]) } else { out + &format!("%{b:02X}") }
    })
}
pub fn encoded_path(path: &str) -> String {
    encoded(path, b"/!$&'()*+,;=:@")
}

/// Gitea refuses because of what the token may do, and not because of what the account may do.
fn lacks_scope(body: &[u8]) -> bool {
    #[derive(Deserialize)]
    struct Refusal {
        message: String,
    }
    serde_json::from_slice::<Refusal>(body).is_ok_and(|r| r.message.starts_with("token does not have at least one of required scope(s)"))
}

/// One look at what is open in Gitea.
pub struct Snapshot {
    pub result: Result<Overview, GiteaError>,
    /// Set even if something arrived anyway.
    pub pause: Option<Pause>,
    /// What was chosen, with the names that the repositories have now.
    pub choice: Choice,
    /// To be passed on to the next look, also after a restart.
    pub meant: Meant,
}

pub struct Gitea {
    connection: Connection,
    kept: Kept,
    account: Option<Account>,
}

impl Gitea {
    /// `base`: without a slash at the end. `recheck`: this is how long Gitea has to check a pull request again.
    pub fn new(base: &str, token: &str, authorities: &Authorities, environment: impl Fn(&str) -> Option<String>, recheck: Duration) -> Result<Self, LoadError> {
        let client = Client::new(base, authorities, environment).map_err(LoadError::Network)?;
        let authorization = format!("token {token}");
        let connection = Connection { client, authorization, recheck, events: Mutex::default(), seen: Mutex::default(), running: Mutex::default(), is_free: Condvar::new() };
        Ok(Self { connection, kept: Kept::default(), account: None })
    }

    /// Whose token it is, asked again even if it is known already. An error if it may do more or less than read.
    pub fn check(&mut self) -> (Result<Account, GiteaError>, Option<Pause>) {
        *self.connection.events() = Events::default();
        (self.verify(), self.connection.events().pause)
    }
    fn verify(&mut self) -> Result<Account, GiteaError> {
        #[derive(Deserialize)]
        struct User {
            id: i64,
            login: String,
        }
        #[derive(Deserialize)]
        struct Token {
            scopes: Option<BTreeSet<String>>,
            user: Option<User>,
        }
        self.account = None;
        let a = self.ask("token")?;
        match a.status {
            200 => {}
            401 => return Err(AccessError::Rejected.into()),
            404 => return Err(self.too_old()?.into()),
            code => return Err(LoadError::Http(code).into()),
        }
        let Ok(t) = serde_json::from_slice::<Token>(&a.body) else { return Err(AccessError::NotGitea.into()) };
        let (scopes, wanted) = (t.scopes.unwrap_or_default(), ["read:issue", "read:repository"]);
        if scopes.iter().any(|s| s != "public-only" && !wanted.contains(&s.as_str())) {
            return Err(AccessError::TooManyScopes.into());
        }
        if scopes.contains("public-only") {
            return Err(AccessError::PublicOnly.into());
        }
        if scopes.len() < wanted.len() {
            return Err(AccessError::MissingScopes.into());
        }
        // Without an id Gitea would return the repositories of the whole server.
        let u = t.user.filter(|u| u.id > 0).ok_or(LoadError::Unreadable)?;
        Ok(self.account.insert(Account { id: u.id, name: u.login }).clone())
    }
    fn too_old(&self) -> Result<AccessError, LoadError> {
        #[derive(Deserialize)]
        struct Version {
            version: String,
        }
        let a = self.ask("version")?;
        let version = (a.status == 200).then(|| serde_json::from_slice::<Version>(&a.body).ok()).flatten();
        Ok(version.map_or(AccessError::NotGitea, |v| AccessError::TooOld(v.version)))
    }
    fn ask(&self, path: &str) -> Result<Answer, LoadError> {
        self.connection.ask(path).map_err(|e| if e == Failure::TooLarge { LoadError::TooLarge } else { LoadError::Network(e) })
    }

    /// Everything that is open. Verifies the token the first time, and again if a scope turns out to be missing.
    pub fn snapshot(&mut self, choice: &Choice, meant: &Meant, now: Date) -> Snapshot {
        *self.connection.events() = Events::default();
        let (mut choice, mut meant) = (choice.clone(), meant.clone());
        let mut result = self.look(&mut choice, &mut meant, now);
        match &result {
            Ok(o) if o.not_loaded.is_empty() => {}
            Ok(_) => self.kept.forget(),
            Err(e) => {
                self.kept.forget();
                match e {
                    GiteaError::Load(LoadError::Http(401)) => {
                        self.account = None;
                        result = Err(AccessError::Rejected.into());
                    }
                    // Nothing arrived at all, so it is the server and not a single pull request.
                    GiteaError::Load(LoadError::Http(500..) | LoadError::Network(_)) => self.connection.events().slow_down(None),
                    _ => {}
                }
            }
        }
        Snapshot { result, pause: self.connection.events().pause, choice, meant }
    }
    /// Only if it succeeds does it change the two.
    fn look(&mut self, choice: &mut Choice, meant: &mut Meant, now: Date) -> Result<Overview, GiteaError> {
        let account = match &self.account {
            Some(a) => a.id,
            None => self.verify()?.id,
        };
        // Whoever changed the settings may know about a new name that is not known here yet.
        if !meant.is_for(choice) {
            self.kept.forget();
        }
        let mut tries = 0;
        let result = loop {
            tries += 1;
            self.connection.seen().is_renamed = false;
            let used = meant.applied(choice, &self.connection.seen().names).1;
            let result = Look { source: &self.connection, kept: &self.kept, account, now }.load(&used);
            let seen = self.connection.seen();
            let (next, settled) = meant.applied(choice, &seen.names);
            // Nothing that is kept fits any more, and a hidden repository may have been loaded.
            if result.is_ok() && tries < 3 && (seen.is_renamed || settled != used) {
                self.kept.forget();
                continue;
            }
            if result.is_ok() {
                (*choice, *meant) = (used, next);
            }
            break result;
        };
        if self.connection.events().lacks_scope {
            self.verify()?;
        }
        Ok(result?)
    }

    /// The labels that can be chosen in the app, from the repositories in `o`. Whatever does not answer is left out.
    pub fn labels(&self, o: &Overview, now: Date) -> BTreeSet<String> {
        #[derive(Deserialize)]
        struct Label {
            id: i64,
            name: String,
        }
        impl Entry for Label {
            type Id = i64;
            fn id(&self) -> i64 {
                self.id
            }
        }
        *self.connection.events() = Events::default();
        let look = Look { source: &self.connection, kept: &self.kept, account: 0, now };
        let repos: BTreeSet<&String> = o.complete_repos.iter().chain(o.pulls.iter().map(|p| &p.repo)).collect();
        let found = gather(&Vec::from_iter(repos), |r| look.all::<Option<Vec<Label>>>(&format!("{r}/labels"), &[], false).unwrap_or_default());
        let used = o.pulls.iter().flat_map(|p| p.pr.labels()).map(str::to_owned);
        found.into_iter().flatten().map(|l| l.name).chain(used).collect()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn how_long_to_pause() {
        let now = Date::read("2026-12-23T12:00:00Z").unwrap();
        for (header, expected) in [
            ("90", Some(90)),
            (" 90 ", Some(90)),
            ("-5", Some(0)),
            ("Wed, 23 Dec 2026 12:01:30 GMT", Some(90)),
            ("Wed, 23 Dec 2026 11:00:00 GMT", Some(0)),
            ("soon", None),
            ("", None),
        ] {
            assert_eq!(seconds(header, now), expected, "{header}");
        }
        assert_eq!(seconds("90", now), Some(90));
        let mut e = Events::default();
        for after in [None, Some(30), Some(10), None] {
            e.slow_down(after);
        }
        assert_eq!(e.pause, Some(Pause { after: Some(30) }));
    }

    #[test]
    fn branches_with_odd_names() {
        assert_eq!(encoded_path("a/b/branches/fix/ä #1?%2F+x"), "a/b/branches/fix/%C3%A4%20%231%3F%252F+x");
        assert_eq!(encoded("2026-12-26T11:59:30Z a+b&c=d", b":,"), "2026-12-26T11:59:30Z%20a%2Bb%26c%3Dd");
    }

    #[test]
    fn a_missing_scope_is_not_a_missing_permission() {
        assert!(lacks_scope(br#"{"message":"token does not have at least one of required scope(s), required=[read:issue], token scope=read:repository"}"#));
        assert!(!lacks_scope(br#"{"message":"user should have admin access"}"#) && !lacks_scope(b"<html>"));
    }
}
