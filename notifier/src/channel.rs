//! Through our relay to LGTM on the iPhone. The app stores the settings there, encrypted, and reads the state of the notifier.

use crate::{
    authorities::Authorities,
    date::Date,
    keys::SenderKey,
    memory::{AppMemory, Keeper},
    message::{Content, Item, Notice},
    ntfy::NtfyChannel,
    problem::Problem,
    relay::{Relay, RelayError, Stored},
    rules::notifying::Due,
    server::Server,
    settings::{Choice, Settings},
    setup_code::SetupCode,
    slot::SlotError,
    state::{Catalog, State, Trouble},
};
use std::rc::Rc;

/// One line per event. Never gets a token, the setup code, an address at the relay, a title or a repository.
pub type Log = Rc<dyn Fn(&str)>;

/// The state says at least this often that the notifier is still running. The app gets suspicious after an hour. In seconds, like all of them.
const REPORT_INTERVAL: f64 = 900.0;
/// A notifier that is not in charge must not cover up what the other one says.
const NEWCOMER_INTERVAL: f64 = 3600.0;
/// Right after pairing, someone looks at the app and waits. Otherwise the other one would cover it up for an hour.
const PAIRING_INTERVAL: f64 = 60.0;
const PAIRING_TIME: f64 = 900.0;
/// A longer break is not about the last minute but about the whole day.
const DAY_LIMIT: i64 = 300;
const DAY: i64 = 86_400;

/// Something the user should hear about.
#[derive(Clone, Copy, Debug)]
pub enum Message<'a> {
    Pull(&'a Due),
    /// Too many to send them one by one. The number of pull requests.
    Several(usize),
    /// The first look worked.
    SetUp,
    AccessTrouble,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Delivery {
    Accepted,
    /// Nobody wants this one any more. The next one may be different.
    Dropped,
    /// Again later, if it still applies then. The next one would not get through now either.
    Later,
}

pub enum Chosen {
    Ready(Choice, Sending),
    /// Notifications are turned off. What happens meanwhile is never reported.
    Off,
    Unavailable(Problem),
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Sending {
    On,
    /// The notifier only keeps track. What still applies later is sent then.
    Paused,
    /// The same, but it stays that way until someone agrees.
    NeedsConsent,
}

/// What the user can see about the notifier without reading its log.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Report {
    pub account: Option<String>,
    pub trouble: Option<Trouble>,
    pub catalog: Catalog,
}

/// The way a notification leaves. Everything else does not know which one it is.
pub enum Channel {
    App(Box<AppChannel>),
    Ntfy(Box<NtfyChannel>),
}
impl Channel {
    pub fn gitea(&self) -> &Server {
        match self {
            Self::App(c) => &c.gitea,
            Self::Ntfy(c) => &c.gitea,
        }
    }
    /// What is chosen, asked before every look.
    pub fn choice(&mut self, keeper: &mut Keeper, now: Date) -> Chosen {
        match self {
            Self::App(c) => c.choice(keeper, now),
            Self::Ntfy(c) => c.choice(keeper, now),
        }
    }
    pub fn deliver(&mut self, m: Message, keeper: &mut Keeper, now: Date) -> Delivery {
        match self {
            Self::App(c) => c.deliver(m, keeper, now),
            Self::Ntfy(c) => c.deliver(m, keeper, now),
        }
    }
    /// Why the last notification did not get through. The app hears about that in another way.
    pub fn trouble(&self) -> Option<&Problem> {
        match self {
            Self::App(_) => None,
            Self::Ntfy(c) => c.trouble(),
        }
    }
    /// After each round, for whoever does not read the log.
    pub fn report(&mut self, r: Report, problem: Option<&Problem>, keeper: &mut Keeper, now: Date) {
        match self {
            Self::App(c) => c.report(r, keeper, now),
            Self::Ntfy(c) => c.report(problem, keeper, now),
        }
    }
}

struct Off {
    since: Date,
    next: Date,
    is_blocked: bool,
}

pub struct AppChannel {
    pub code: SetupCode,
    pub gitea: Server,
    relay: Relay,
    log: Log,
    version: String,
    latest: Option<Settings>,
    tag: Option<String>,
    off: Option<Off>,
    full_until: Option<Date>,
    /// The relay does not answer or wants a break.
    wait_until: Option<Date>,
    failures: u32,
    is_newcomer: bool,
    /// The QR code that brought the setup code, and when that was. `None`: it is from the file.
    pairing: Option<(String, Date)>,
    /// With the number of the settings back then.
    reported: Option<(Report, Option<i64>, Date)>,
}

impl AppChannel {
    pub fn new(code: SetupCode, authorities: &Authorities, environment: impl Fn(&str) -> Option<String>, log: Log, version: &str) -> Result<Self, Problem> {
        let (gitea, relay) = Server::parse(&code.gitea).zip(Server::parse(&code.relay)).ok_or(Problem::BadSetupCode)?;
        let relay = Relay::new(&relay, &code.address, authorities, environment).map_err(|_| Problem::RelayUnreachable)?;
        Ok(Self {
            code,
            gitea,
            relay,
            log,
            version: version.to_owned(),
            latest: None,
            tag: None,
            off: None,
            full_until: None,
            wait_until: None,
            failures: 0,
            is_newcomer: false,
            pairing: None,
            reported: None,
        })
    }

    /// Of the setup code this channel has. Another QR code can bring the same one again, and then the app waits for a word about that.
    pub fn set_pairing(&mut self, new: Option<(String, Date)>) {
        if new != self.pairing {
            self.pairing = new;
            self.reported = None;
        }
    }

    // Settings

    pub fn choice(&mut self, keeper: &mut Keeper, now: Date) -> Chosen {
        if let Some(off) = self.off.as_ref().filter(|o| now < o.next) {
            return if off.is_blocked { Chosen::Unavailable(Problem::RelayBlocked) } else { Chosen::Off };
        }
        if self.must_wait(now) {
            return Chosen::Unavailable(Problem::RelayUnreachable);
        }
        let stored = match self.relay.settings(self.tag.as_deref()) {
            Ok(s) => s,
            Err(e) => return self.refused(e, now),
        };
        self.failures = 0;
        if self.off.take().is_some() {
            // The app waits for a sign of life now.
            self.reported = None;
            (self.log)("Notifications are on again.");
        }
        match stored {
            Stored::Nothing => {
                self.forget();
                return Chosen::Unavailable(Problem::SettingsMissing);
            }
            Stored::Unchanged => {}
            Stored::Found { sealed, tag } => {
                if let Err(p) = self.take(&sealed, tag, keeper) {
                    return Chosen::Unavailable(p);
                }
            }
        }
        let Some((latest, app)) = self.latest.as_ref().zip(keeper.memory.app.as_ref()) else { return Chosen::Unavailable(Problem::SettingsUnreadable) };

        let (choice, is_newcomer) = (latest.choice.clone(), !latest.accepts(&app.key.id()));
        if is_newcomer != self.is_newcomer {
            self.is_newcomer = is_newcomer;
            self.reported = None;
            (self.log)(if is_newcomer {
                "Another notifier already uses this setup code. Open LGTM on your iPhone and let this one take over. Until then it sends nothing."
            } else {
                "This notifier has taken over."
            });
        }
        if is_newcomer && !app.announced {
            let d = self.send(&Content::Notice(Notice::NewSender), "new-sender", now);
            remember(d, keeper, |a| a.announced = true);
        } else if !is_newcomer && app.announced {
            remember(Delivery::Accepted, keeper, |a| a.announced = false);
        }
        self.full_until = self.full_until.filter(|t| now < *t);
        let sending = match self.full_until {
            _ if is_newcomer => Sending::NeedsConsent,
            Some(_) => Sending::Paused,
            None => Sending::On,
        };
        Chosen::Ready(choice, sending)
    }

    fn take(&mut self, sealed: &[u8], tag: Option<String>, keeper: &mut Keeper) -> Result<(), Problem> {
        // Whatever cannot be read is asked for in full again next time.
        self.tag = None;
        let new = Settings::open(sealed, &self.code).map_err(|e| if e == SlotError::TooNew { Problem::SettingsTooNew } else { Problem::SettingsUnreadable })?;
        let highest = keeper.memory.app.as_ref().map_or(0, |a| a.number);
        if !new.is_valid_after(highest) {
            // Someone has replayed old ones, or the relay comes from a backup. The newer ones still apply if they are known.
            return if self.latest.is_some() { Ok(()) } else { Err(Problem::SettingsUnreadable) };
        }
        if new.number > highest {
            keeper.change(|m| m.app.iter_mut().for_each(|a| a.number = new.number)).map_err(|_| Problem::StateFolder)?;
        }
        self.latest = Some(new);
        self.tag = tag;
        Ok(())
    }

    fn refused(&mut self, e: RelayError, now: Date) -> Chosen {
        let since = self.off.as_ref().map_or(now, |o| o.since);
        match e {
            RelayError::UnknownAddress => {
                if self.off.is_none() {
                    (self.log)("Notifications are turned off on the iPhone. Asking again every few minutes, after a day every hour.");
                }
                self.off = Some(Off { since, next: now + if now - since < DAY as f64 { 300.0 } else { 3600.0 }, is_blocked: false });
                self.forget();
                Chosen::Off
            }
            RelayError::Blocked => {
                self.off = Some(Off { since, next: now + DAY as f64, is_blocked: true });
                self.forget();
                Chosen::Unavailable(Problem::RelayBlocked)
            }
            _ => {
                self.wait_until = e.pause(self.failures).map(|s| now + s as f64).or(self.wait_until);
                self.failures += 1;
                Chosen::Unavailable(Problem::RelayUnreachable)
            }
        }
    }
    fn must_wait(&self, now: Date) -> bool {
        self.wait_until.is_some_and(|t| now < t)
    }
    fn forget(&mut self) {
        self.latest = None;
        self.tag = None;
    }

    // Notifications

    pub fn deliver(&mut self, m: Message, keeper: &mut Keeper, now: Date) -> Delivery {
        match m {
            Message::Pull(d) => {
                let (server, repo, reason) = (self.gitea.display.clone(), d.repo.clone(), d.reason.key());
                let item = Item { server, repo, number: d.number, reason: reason.into(), title: d.title.clone(), checks: d.checks.clone(), is_new: d.is_new };
                // A new commit replaces the notification about the old one.
                self.send(&Content::Item(item), &format!("{} {reason}", d.id.to_lowercase()), now)
            }
            Message::Several(n) => self.send(&Content::Several(n), "several", now),
            Message::AccessTrouble => self.send(&Content::Notice(Notice::Access), "access", now),
            Message::SetUp if keeper.memory.app.as_ref().is_some_and(|a| a.welcomed) => Delivery::Dropped,
            Message::SetUp => {
                let d = self.send(&Content::Notice(Notice::SetUp), "set-up", now);
                remember(d, keeper, |a| a.welcomed = true);
                d
            }
        }
    }

    fn send(&mut self, content: &Content, subject: &str, now: Date) -> Delivery {
        let Some(latest) = self.latest.as_ref().filter(|_| self.off.is_none() && self.full_until.is_none()) else { return Delivery::Later };
        let sent = match content.seal(&self.code.address, now.unix(), &latest.public_key) {
            Ok(sealed) => self.relay.send(&sealed, DAY, &self.code.collapse_id(subject)),
            Err(_) => Err(RelayError::TooLarge),
        };
        match sent {
            Ok(()) => Delivery::Accepted,
            // The address stays valid, the iPhone just does not want anything right now.
            Err(RelayError::DeviceUnregistered) => Delivery::Dropped,
            Err(RelayError::TooLarge | RelayError::UnknownApp) => {
                // Would fail again every minute.
                (self.log)("A notification could not be sent, and it would not work later either. Please report this.");
                Delivery::Dropped
            }
            Err(RelayError::RateLimited { after }) => {
                if let Some(after) = after.filter(|a| *a > DAY_LIMIT) {
                    self.full_until = Some(now + after.min(DAY) as f64);
                    (self.log)("The relay takes no more notifications today. What still applies later is sent then.");
                }
                Delivery::Later
            }
            Err(e) => {
                if [RelayError::UnknownAddress, RelayError::Blocked].contains(&e) {
                    self.refused(e, now);
                }
                Delivery::Later
            }
        }
    }

    // State

    pub fn report(&mut self, mut r: Report, keeper: &Keeper, now: Date) {
        let Some(app) = keeper.memory.app.as_ref().filter(|_| self.off.is_none() && !self.must_wait(now)) else { return };
        r.trouble = r.trouble.or(self.full_until.map(|_| Trouble::Limit));
        let number = self.latest.as_ref().map(|l| l.number);
        if let Some((last, last_number, at)) = &self.reported {
            let is_awaited = self.pairing.as_ref().is_some_and(|(_, since)| (now - *since).abs() < PAIRING_TIME);
            let is_due = now - *at
                >= match self.is_newcomer {
                    true if is_awaited => PAIRING_INTERVAL,
                    true => NEWCOMER_INTERVAL,
                    false => REPORT_INTERVAL,
                };
            if !is_due && (self.is_newcomer || *last == r && *last_number == number) {
                return;
            }
        }
        match self.sealed(&r, &app.key, now).map(|s| self.relay.put_state(&s)) {
            Ok(Ok(())) => self.reported = Some((r, number, now)),
            Ok(Err(e @ RelayError::UnknownAddress)) => {
                self.refused(e, now);
            }
            _ => {}
        }
    }

    /// The state always has the same length. If a Gitea has more labels than fit, some are left out.
    fn sealed(&self, r: &Report, key: &SenderKey, now: Date) -> Result<Vec<u8>, SlotError> {
        let mut state = State {
            account: r.account.clone(),
            at: now.unix(),
            version: self.version.clone(),
            problem: r.trouble,
            catalog: Some(r.catalog.clone()),
            used_settings: self.latest.as_ref().map(|l| l.number),
            misunderstood: self.latest.as_ref().is_some_and(|l| l.misunderstood),
            pairing: self.pairing.as_ref().map(|(mark, _)| mark.clone()),
        };
        loop {
            match (state.seal(&self.code, key), &mut state.catalog) {
                (Err(SlotError::TooLarge), Some(c)) if !c.labels.is_empty() => c.labels.truncate(c.labels.len() * 3 / 4),
                (sealed, _) => return sealed,
            }
        }
    }
}

/// If it cannot be written, it stays in memory anyway. The next look says so.
fn remember(d: Delivery, keeper: &mut Keeper, f: impl Fn(&mut AppMemory)) {
    if d == Delivery::Accepted {
        let _ = keeper.change(|m| m.app.iter_mut().for_each(f));
    }
}
