//! The mailboxes at the relay, the way `docs/api.md` in push-relay describes them. `pair.rs` checks that with the sequences from there.
#![allow(dead_code)]

use super::net::{Reply, Request, reply};
use serde_json::json;
use std::{collections::HashMap, time::Instant};

const TIME: u64 = 600;
const EXTRA: u64 = 30;

struct Mailbox {
    ends: u64,
    content: Option<Vec<u8>>,
    is_cancelled: bool,
}
pub struct Mailboxes {
    all: HashMap<String, Mailbox>,
    began: Instant,
    /// Set by hand, in addition to the real time.
    pub skipped: u64,
    pub limit: usize,
}
impl Default for Mailboxes {
    fn default() -> Self {
        Self { all: HashMap::new(), began: Instant::now(), skipped: 0, limit: 4096 }
    }
}

impl Mailboxes {
    /// As if the relay had started again.
    pub fn forget(&mut self) {
        self.all.clear();
    }
    pub fn answer(&mut self, r: &Request) -> Reply {
        let error = |status, word: &str| reply(status, json!({"error": word}).to_string());
        let now = self.began.elapsed().as_secs() + self.skipped;
        let who = r.header("Authorization").and_then(|h| h.strip_prefix("Bearer prm_")).filter(|k| k.len() == 43);
        let Some(who) = who.map(str::to_owned) else { return error(400, "bad_credentials") };
        self.all.retain(|_, m| now < m.ends + if m.content.is_some() { EXTRA } else { 0 });
        let there = self.all.get_mut(&who);
        let gone = || error(410, "unknown_pairing");
        match (r.method.as_str(), there) {
            ("POST", Some(m)) if m.is_cancelled || now >= m.ends => gone(),
            ("POST", Some(m)) => reply(201, json!({"expires_in": m.ends - now}).to_string()),
            ("POST", None) => {
                self.all.insert(who, Mailbox { ends: now + TIME, content: None, is_cancelled: false });
                reply(201, json!({"expires_in": TIME}).to_string())
            }
            ("PUT", _) if r.body.is_empty() => error(400, "bad_request"),
            ("PUT", _) if r.body.len() > self.limit => error(413, "too_large"),
            ("DELETE", None) => reply(204, ""),
            (_, None) => gone(),
            ("DELETE", Some(m)) if m.content.is_some() => error(409, "pairing_used"),
            ("DELETE", Some(m)) => {
                m.is_cancelled = true;
                reply(204, "")
            }
            (_, Some(m)) if m.is_cancelled => gone(),
            ("GET", Some(m)) => m.content.clone().map_or_else(|| reply(204, ""), |c| reply(200, c)),
            ("PUT", Some(m)) => match &m.content {
                Some(c) if *c != r.body => error(409, "pairing_used"),
                _ => {
                    m.content = Some(r.body.clone());
                    reply(204, "")
                }
            },
            _ => error(400, "bad_request"),
        }
    }
}
