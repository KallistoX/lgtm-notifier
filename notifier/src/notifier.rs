//! Looks at Gitea, compares with what it knows and passes on what is new.

use crate::{
    authorities::Authorities,
    channel::{AppChannel, Channel, Chosen, Delivery, Log, Message, Report, Sending},
    config::Config,
    date::Date,
    gitea::{Account, Gitea},
    memory::{AppMemory, Keeper, Memory, NotificationState, NtfyMemory},
    ntfy::NtfyChannel,
    pairing::Paired,
    problem::Problem,
    rules::notifying::{Due, Reason},
    secret_files::{SecretFile, SecretFiles},
    settings::Choice,
    state::{Catalog, CatalogEntry},
};
use std::{collections::BTreeSet, io, thread, time::Duration};

/// More than this at once become a single notification.
const MANY: usize = 5;
/// Without a look that worked, the container counts as unhealthy after this time. In seconds, like all of them.
const GRACE: f64 = 1800.0;
const LONGEST_PAUSE: f64 = 900.0;
/// Many commits in a row must not use up the ten requests a minute that the relay allows.
const SHORTEST_PAUSE: f64 = 10.0;
/// A token can lose its scopes only by being deleted, but an account can be locked.
const CHECK_INTERVAL: f64 = 3600.0;
const SIGN_OF_LIFE: f64 = 300.0;

pub struct Notifier {
    config: Config,
    authorities: Authorities,
    environment: fn(&str) -> Option<String>,
    log: Log,
    version: String,
    /// This is how long Gitea has to check a pull request again.
    recheck: Duration,
    files: SecretFiles,
    keeper: Keeper,

    channel: Option<Channel>,
    /// With the token it was made for.
    gitea: Option<(String, Gitea)>,
    account: Option<Account>,
    checked: Option<Date>,
    labels: Vec<String>,
    labels_read: Option<Date>,
    /// No look at Gitea before this.
    next_look: Option<Date>,
    failures: u32,
    /// And when it was said the last time.
    problem: Option<(Problem, Date)>,
    alive: Option<Date>,
}

fn is_due(last: Option<Date>, interval: f64, now: Date) -> bool {
    last.is_none_or(|l| now - l >= interval)
}
fn unwritable(_: io::Error) -> Problem {
    Problem::StateFolder
}

impl Notifier {
    pub fn new(config: Config, authorities: Authorities, environment: fn(&str) -> Option<String>, log: Log, version: &str, recheck: Duration) -> Self {
        Self {
            files: SecretFiles(config.secrets.clone()),
            keeper: Keeper::new(&config.state),
            config,
            authorities,
            environment,
            log,
            version: version.to_owned(),
            recheck,
            channel: None,
            gitea: None,
            account: None,
            checked: None,
            labels: vec![],
            labels_read: None,
            next_look: None,
            failures: 0,
            problem: None,
            alive: None,
        }
    }

    pub fn run(mut self) -> ! {
        loop {
            let next = self.round(Date::now());
            thread::sleep(Duration::from_secs_f64((next - Date::now()).clamp(1.0, LONGEST_PAUSE)));
        }
    }

    /// One look with everything around it. Returns when to come back.
    pub fn round(&mut self, now: Date) -> Date {
        // The settings and the state are also due while Gitea needs a break.
        let regular = now + (self.config.interval as f64).min(LONGEST_PAUSE);
        let next = self.current_channel().and_then(|mut channel| {
            let next = self.round_with(&mut channel, regular, now);
            self.channel = Some(channel);
            next
        });
        next.unwrap_or_else(|p| {
            self.note(p, now);
            regular
        })
    }
    fn round_with(&mut self, channel: &mut Channel, regular: Date, now: Date) -> Result<Date, Problem> {
        match channel.choice(&mut self.keeper, now) {
            Chosen::Unavailable(p) => {
                self.note(p, now);
                channel.report(self.report(), self.problem.as_ref().map(|p| &p.0), &mut self.keeper, now);
            }
            Chosen::Off => {
                self.problem = None;
                // Whatever happens meanwhile is not reported later.
                self.change(|m| {
                    m.state.mute();
                    m.healthy_until = Some(regular + GRACE);
                })?;
                self.next_look = None;
                self.running("Notifications are turned off.", now);
            }
            Chosen::Ready(choice, sending) => {
                // A new token is worth a try at once.
                let has_new_token = self.gitea.as_ref().is_some_and(|(token, _)| self.files.token().as_ref() != Ok(token));
                if has_new_token || self.next_look.is_none_or(|n| now >= n) {
                    self.look(&choice, sending, channel, now);
                }
                channel.report(self.report(), self.problem.as_ref().map(|p| &p.0), &mut self.keeper, now);
                let next = self.next_look.unwrap_or(now).max(now + SHORTEST_PAUSE);
                return Ok(regular.min(next));
            }
        }
        Ok(regular)
    }

    // Setup code and token

    /// Out of `self`, and it has to come back.
    fn current_channel(&mut self) -> Result<Channel, Problem> {
        match (self.files.has(SecretFile::SetupCode), self.files.has(SecretFile::NtfyUrl)) {
            (true, true) => Err(Problem::TwoWays),
            (false, true) => self.ntfy_channel(),
            _ => self.app_channel(),
        }
    }

    fn ntfy_channel(&mut self) -> Result<Channel, Problem> {
        let (topic, login) = (self.files.topic()?, self.files.login()?);
        let gitea = self.config.ntfy.gitea.clone().ok_or(Problem::MissingAddress)?;
        if let Some(c) = self.channel.take_if(|c| matches!(c, Channel::Ntfy(n) if n.is_for(&topic, login.as_ref()))) {
            return Ok(c);
        }
        let fingerprint = topic.fingerprint();
        self.change(|m| match &mut m.ntfy {
            Some(n) if n.gitea == gitea.base && n.topic == fingerprint => {}
            // Another topic for the same Gitea. What was sent stays sent.
            Some(n) if n.gitea == gitea.base => *n = NtfyMemory::new(gitea.base.clone(), fingerprint),
            _ => *m = Memory { ntfy: Some(NtfyMemory::new(gitea.base.clone(), fingerprint)), ..Memory::default() },
        })?;
        let new = NtfyChannel::new(topic, login, gitea, self.config.ntfy.clone(), &self.authorities, self.environment, self.log.clone())?;
        self.start_over();
        Ok(Channel::Ntfy(Box::new(new)))
    }

    fn app_channel(&mut self) -> Result<Channel, Problem> {
        // Before the token: Without the code there is nobody who could be told about it.
        let (code, pairing) = match self.files.setup_code() {
            Ok(code) => (code, None),
            Err(p @ (Problem::MissingFile(_) | Problem::EmptyFile(_))) => match Paired::read(&self.config.state) {
                Some(paired) => (paired.code, Some((paired.mark, Date::from_unix(paired.at as f64)))),
                // Whoever has set this wants ntfy, and only that file is not there yet.
                None if self.config.ntfy.first.is_some() => return Err(self.files.topic().err().unwrap_or(p)),
                None => return Err(p),
            },
            Err(p) => return Err(p),
        };
        if let Some(name) = self.config.ntfy.first {
            return Err(Problem::OnlyForNtfy(name));
        }
        if let Some(Channel::App(mut c)) = self.channel.take_if(|c| matches!(c, Channel::App(a) if a.code == code)) {
            c.set_pairing(pairing);
            return Ok(Channel::App(c));
        }
        let fingerprint = code.fingerprint();
        self.change(|m| {
            // Another code can mean another Gitea. Nothing from before applies there.
            if m.app.as_ref().is_none_or(|a| a.code != fingerprint) {
                *m = Memory { app: Some(AppMemory::new(fingerprint)), ..Memory::default() };
            }
        })?;
        let mut new = AppChannel::new(code, &self.authorities, self.environment, self.log.clone(), &self.version)?;
        new.set_pairing(pairing);
        self.start_over();
        Ok(Channel::App(Box::new(new)))
    }
    fn start_over(&mut self) {
        self.gitea = None;
        self.labels_read = None;
        self.next_look = None;
    }

    /// For the token that is in the file now.
    fn prepare_gitea(&mut self, channel: &Channel) -> Result<(), Problem> {
        let token = self.files.token()?;
        if self.gitea.as_ref().is_none_or(|(t, _)| *t != token) {
            self.gitea = None;
            let base = self.config.internal_address.as_ref().unwrap_or(&channel.gitea().base);
            let new = Gitea::new(base, &token, &self.authorities, self.environment, self.recheck)?;
            self.gitea = Some((token, new));
            self.account = None;
            self.checked = None;
            self.failures = 0;
        }
        Ok(())
    }
    fn gitea(&mut self) -> &mut Gitea {
        &mut self.gitea.as_mut().expect("prepared").1
    }
    fn change<T>(&mut self, f: impl FnOnce(&mut Memory) -> T) -> Result<T, Problem> {
        self.keeper.change(f).map_err(unwritable)
    }

    // Gitea

    fn look(&mut self, choice: &Choice, sending: Sending, channel: &mut Channel, now: Date) {
        let Err(p) = self.try_look(choice, sending, channel, now) else { return };
        // Asking every minute with a token that does not work can look like an attack. A new one is used at once.
        if matches!(p, Problem::Access(_)) && p.needs_someone() {
            self.next_look = Some(self.next_look.map_or(now + LONGEST_PAUSE, |n| n.max(now + LONGEST_PAUSE)));
        }
        let is_about_token = p.is_about_token();
        self.note(p, now);
        if is_about_token && sending == Sending::On && !self.keeper.memory.access_reported && channel.deliver(Message::AccessTrouble, &mut self.keeper, now) == Delivery::Accepted {
            // If it cannot be written, it stays in memory.
            let _ = self.change(|m| m.access_reported = true);
        }
    }
    fn try_look(&mut self, choice: &Choice, sending: Sending, channel: &mut Channel, now: Date) -> Result<(), Problem> {
        self.prepare_gitea(channel)?;
        if is_due(self.checked, CHECK_INTERVAL, now) {
            self.check(now)?;
        }
        let meant = self.keeper.memory.repos.clone();
        let s = self.gitea().snapshot(choice, &meant, now);
        self.schedule(s.pause.is_some(), s.pause.and_then(|p| p.after), now);
        let overview = s.result?;

        if s.pause.is_none() && is_due(self.labels_read, CHECK_INTERVAL, now) {
            self.labels = self.gitea().labels(&overview, now).into_iter().collect();
            self.labels_read = Some(now);
        }
        let healthy_until = (sending != Sending::NeedsConsent).then(|| self.next_look.map_or(now, |n| n.max(now)) + GRACE);
        let catalog = self.catalog();
        let healthy_before = self.keeper.memory.healthy_until;
        let outcome = self.change(|m| {
            m.access_reported = false;
            m.healthy_until = healthy_until;
            m.repos = s.meant;
            m.state.compare(&overview, &s.choice, &catalog, now)
        })?;
        if s.pause.is_none()
            && let Some(again) = outcome.look_again
        {
            self.next_look = Some(self.next_look.map_or(again, |n| n.min(again)));
        }
        if sending == Sending::On && channel.deliver(Message::SetUp, &mut self.keeper, now) != Delivery::Later {
            self.deliver(&outcome.due, channel, now)?;
        }
        // Reading from Gitea is worth nothing if nobody hears about it.
        if let Some(p) = channel.trouble().cloned() {
            self.change(|m| m.healthy_until = healthy_before)?;
            return Err(p);
        }
        if self.problem.take().is_some() {
            (self.log)("Works again.");
        }
        // Until someone agrees it sends nothing, so it does not claim to run either.
        if sending != Sending::NeedsConsent {
            self.running(&format!("Open pull requests: {}.", overview.pulls.len()), now);
        }
        Ok(())
    }

    fn check(&mut self, now: Date) -> Result<(), Problem> {
        let (result, pause) = self.gitea().check();
        let account = result.map_err(|e| {
            let p = Problem::from(e);
            self.schedule(pause.is_some() || !p.needs_someone(), pause.and_then(|p| p.after), now);
            p
        })?;
        self.checked = Some(now);
        if self.account.as_ref() != Some(&account) {
            (self.log)(&format!("Reading Gitea as {}.", account.name));
        }
        let id = account.id;
        self.account = Some(account);
        // Someone else sees other pull requests. Those are not new, only unknown so far.
        self.change(|m| {
            if m.account.replace(id).is_some_and(|old| old != id) {
                m.state.mute();
            }
        })
    }

    /// `is_slow`: The server asked for a break or does not answer. The break gets longer each time.
    fn schedule(&mut self, is_slow: bool, after: Option<i64>, now: Date) {
        let interval = self.config.interval as f64;
        if !is_slow {
            self.failures = 0;
            self.next_look = Some(now + interval);
            return;
        }
        self.failures = (self.failures + 1).min(10);
        let doubled = (interval * f64::from(1 << self.failures)).min(LONGEST_PAUSE.max(interval));
        self.next_look = Some(now + doubled.max(after.unwrap_or(0).min(86_400) as f64));
    }

    fn deliver(&mut self, due: &[Due], channel: &mut Channel, now: Date) -> Result<(), Problem> {
        if due.len() > MANY {
            let pulls: BTreeSet<&String> = due.iter().map(|d| &d.id).collect();
            let d = channel.deliver(Message::Several(pulls.len()), &mut self.keeper, now);
            return self.change(|m| due.iter().for_each(|n| take(&mut m.state, d, n)));
        }
        for n in due {
            let d = channel.deliver(Message::Pull(n), &mut self.keeper, now);
            // After each one: After a crash at most one arrives twice, and the second replaces the first.
            self.change(|m| take(&mut m.state, d, n))?;
            if d == Delivery::Later {
                break;
            }
        }
        Ok(())
    }

    // What others see

    fn catalog(&self) -> Catalog {
        let reasons = [(Reason::Ready, "Ready to merge", true), (Reason::Red, "Checks failed", false), (Reason::New, "New pull request", false)];
        let entry = |(reason, name, on_by_default): (Reason, &str, bool)| CatalogEntry { key: reason.key().into(), name: name.into(), on_by_default };
        Catalog { reasons: reasons.map(entry).into(), labels: self.labels.clone() }
    }
    fn report(&self) -> Report {
        Report { account: self.account.as_ref().map(|a| a.name.clone()), trouble: self.problem.as_ref().and_then(|p| p.0.trouble()), catalog: self.catalog() }
    }

    /// Says it once, and again every hour as long as it lasts.
    fn note(&mut self, p: Problem, now: Date) {
        let said = self.problem.take().filter(|(old, at)| *old == p && now - *at < 3600.0).map(|(_, at)| at);
        if said.is_none() {
            (self.log)(&format!("PROBLEM: {}", p.text()));
        }
        self.alive = None;
        if p.needs_someone() {
            // If this is the reason, it cannot be written either.
            let _ = self.change(|m| m.healthy_until = None);
        }
        self.problem = Some((p, said.unwrap_or(now)));
    }
    /// For whoever watches the log: While everything is fine, this line never stays away for long.
    fn running(&mut self, text: &str, now: Date) {
        if is_due(self.alive, SIGN_OF_LIFE, now) {
            (self.log)(&format!("Running. {text}"));
            self.alive = Some(now);
        }
    }
}

fn take(state: &mut NotificationState, d: Delivery, n: &Due) {
    match d {
        Delivery::Accepted => state.accepted(n),
        Delivery::Dropped => state.dropped(n),
        Delivery::Later => {}
    }
}
