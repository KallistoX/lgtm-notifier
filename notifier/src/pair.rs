//! `lgtm-notifier pair`: shows a QR code, waits for the iPhone and leaves its setup code for the notifier that runs beside it. What it prints goes to whoever
//! started it, not into the log of the container.

use crate::{
    authorities::Authorities,
    config::Config,
    date::Date,
    keys::{base64url, random},
    memory::write_private,
    pairing::{Paired, PairingKey},
    problem::Problem,
    qr,
    relay::{Mailbox, RelayError},
    secret_files::{SecretFile, SecretFiles},
    server::Server,
};
use std::{
    fs,
    path::PathBuf,
    sync::atomic::{AtomicBool, Ordering},
    thread,
    time::{Duration, Instant},
};

/// This long after its time, the relay still hands out what arrived at the last moment.
const EXTRA: Duration = Duration::from_secs(30);

/// Where it gets printed.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Screen {
    /// `size`: columns and rows. `None`: it does not say.
    Terminal { size: Option<(usize, usize)> },
    /// Someone else reads it, for example an agent.
    Pipe,
}

pub struct Pair<'a> {
    pub config: &'a Config,
    pub authorities: &'a Authorities,
    pub environment: fn(&str) -> Option<String>,
    pub print: &'a dyn Fn(&str),
    pub screen: Screen,
    /// Someone pressed Ctrl+C.
    pub stop: &'a AtomicBool,
    /// Between two questions to the relay, which allows one a second.
    pub interval: Duration,
}

/// Why nothing was connected. The setup code from before still counts then.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Refusal {
    /// What is in there counts, so another setup code would never be used.
    FileInTheWay(SecretFile),
    Problem(Problem),
    Relay(RelayError),
    Expired,
    /// Someone started it again in another window.
    Replaced,
    Cancelled,
    /// Cancelled, but by then something had arrived.
    CancelledTooLate,
    /// Something arrived, but it was not sealed for this QR code or is no setup code.
    NoSetupCode,
}

impl Refusal {
    pub fn text(&self) -> String {
        match self {
            Self::FileInTheWay(f) => {
                format!("There is something in secrets/{}, and the notifier uses that. To use a QR code instead, delete that file and run this again.", f.name())
            }
            Self::Problem(p) => p.text(),
            Self::Relay(RelayError::RateLimited { after }) => {
                let minutes = after.unwrap_or(60).clamp(1, 86_400).unsigned_abs().div_ceil(60);
                format!("The relay wants a break, there were too many attempts. Try again in {minutes} {}.", if minutes == 1 { "minute" } else { "minutes" })
            }
            Self::Relay(RelayError::Unreachable) => "Cannot reach the relay. Check whether this machine can reach the internet, and try again.".into(),
            Self::Relay(_) => "The relay cannot do this right now. Try again later.".into(),
            Self::Expired => "The QR code has expired. Run this again to get a new one.".into(),
            Self::Replaced => "This was started again somewhere else. Only the QR code there counts.".into(),
            Self::Cancelled => "Cancelled. The QR code no longer works.".into(),
            Self::CancelledTooLate => "Cancelled. A setup code had already arrived, but it is not used. Run this again to connect.".into(),
            Self::NoSetupCode => "What arrived is not a setup code from LGTM. Nothing has changed. Update LGTM and run this again.".into(),
        }
    }
}

impl Pair<'_> {
    /// Returns once the setup code is there for the notifier, with the Gitea in it.
    pub fn run(&self) -> Result<Server, Refusal> {
        for file in [SecretFile::SetupCode, SecretFile::NtfyUrl] {
            if SecretFiles(self.config.secrets.clone()).has(file) {
                return Err(Refusal::FileInTheWay(file));
            }
        }
        let turn = Turn::take(self.config)?;
        let key = PairingKey::new();
        let mailbox = Mailbox::new(&self.config.relay, &key, self.authorities, self.environment).map_err(Refusal::Relay)?;
        // Without a mailbox the app could not do anything with the QR code.
        let time = mailbox.open().map_err(Refusal::Relay)?;
        self.show(&key.line(), time);
        let arrived = self.wait(&mailbox, &turn, Instant::now() + time)?;

        let code = key.open(&arrived).ok_or(Refusal::NoSetupCode)?;
        let gitea = Server::parse(&code.gitea).ok_or(Refusal::NoSetupCode)?;
        turn.check()?;
        let paired = Paired { code, mark: key.mark(), at: Date::now().unix() };
        paired.write(&self.config.state).map_err(|_| Refusal::Problem(Problem::StateFolder))?;
        (self.print)(&format!(
            "\nConnected to {}.\nLeave LGTM open. It takes {} until it says so too.\n\nIf that is not your Gitea, someone else was faster than you. Delete the token of the notifier in your Gitea right now, create a new one and run this again.",
            gitea.base,
            self.duration()
        ));
        Ok(gitea)
    }

    /// Until the notifier has looked for the setup code and told the app about it. Without this it looks as if it had not worked.
    fn duration(&self) -> String {
        match self.config.interval {
            ..=60 => "about a minute".into(),
            n => format!("up to {} minutes", n.unsigned_abs().div_ceil(60)),
        }
    }

    fn show(&self, line: &str, time: Duration) {
        let print = self.print;
        let code = qr::draw(line, self.screen != Screen::Pipe);
        // Below the code are the line, which may need more than one, what comes next, and the cursor.
        let height = |columns: usize| code.lines.len() + line.len().div_ceil(columns.max(1)) + 2;
        let fits = match self.screen {
            Screen::Terminal { size: Some((columns, rows)) } => columns >= code.width && rows >= height(columns),
            _ => true,
        };
        if fits {
            print("In LGTM on your iPhone, open Settings > Notifications > Sender and scan this QR code there. The camera app cannot use it.");
            print(&format!("After that it takes {} until LGTM is connected.\n", self.duration()));
            code.lines.iter().for_each(|l| print(l));
        } else {
            let (columns, rows) = (code.width, height(code.width.max(80)));
            print(&format!("This window is too small for the QR code. Make it at least {columns} columns wide and {rows} rows high and run this again."));
            print("Or copy the line below, and in LGTM on your iPhone open Settings > Notifications > Sender and paste it there.\n");
        }
        print(line);
        let minutes = time.as_secs().div_ceil(60);
        print(&format!("{}Waiting for {minutes} minutes. Ctrl+C cancels.", if fits { "Or paste this line there. " } else { "" }));
    }

    fn wait(&self, mailbox: &Mailbox, turn: &Turn, end: Instant) -> Result<Vec<u8>, Refusal> {
        let mut is_told = false;
        loop {
            let mut pause = self.interval;
            let is_over = Instant::now() >= end;
            match mailbox.fetch() {
                Ok(Some(sealed)) => return Ok(sealed),
                // It would still be there if the relay was restarted and it had to be opened again. Then nobody would pick up what arrives now.
                Ok(None) if is_over => match mailbox.cancel() {
                    Err(RelayError::PairingUsed) => continue,
                    _ => return Err(Refusal::Expired),
                },
                Ok(None) => is_told = false,
                // Somebody cancelled it, its time is up, or the relay was restarted. In the last case the QR code on the screen stays valid.
                Err(RelayError::UnknownPairing) if is_over || mailbox.open() == Err(RelayError::UnknownPairing) => return Err(Refusal::Expired),
                Err(RelayError::UnknownPairing) => {}
                Err(_) if Instant::now() >= end + EXTRA => return Err(Refusal::Expired),
                Err(e) => {
                    if let RelayError::RateLimited { after } = e {
                        pause = Duration::from_secs(after.unwrap_or(5).clamp(1, 60) as u64);
                    }
                    if !std::mem::replace(&mut is_told, true) {
                        (self.print)("Cannot reach the relay right now. Still trying.");
                    }
                }
            }
            if let Err(why) = self.pause(pause, turn) {
                // Otherwise someone could still use the QR code, and nobody would pick it up.
                return Err(match (mailbox.cancel(), why) {
                    (Err(RelayError::PairingUsed), Refusal::Cancelled) => Refusal::CancelledTooLate,
                    (_, why) => why,
                });
            }
        }
    }
    fn pause(&self, time: Duration, turn: &Turn) -> Result<(), Refusal> {
        let end = Instant::now() + time;
        loop {
            if self.stop.load(Ordering::Relaxed) {
                return Err(Refusal::Cancelled);
            }
            turn.check()?;
            let left = end.saturating_duration_since(Instant::now());
            if left.is_zero() {
                return Ok(());
            }
            thread::sleep(left.min(Duration::from_millis(100)));
        }
    }
}

/// Only the one that was started last counts. A closed window does not end the program in the container, it just goes on without anyone seeing it.
struct Turn {
    file: PathBuf,
    own: String,
}
impl Turn {
    /// Also shows whether the setup code can be stored later.
    fn take(config: &Config) -> Result<Self, Refusal> {
        let turn = Self { file: config.state.join("pairing"), own: base64url(random::<16>()) };
        write_private(&turn.file, turn.own.as_bytes()).map_err(|_| Refusal::Problem(Problem::StateFolder))?;
        Ok(turn)
    }
    fn check(&self) -> Result<(), Refusal> {
        if fs::read(&self.file).is_ok_and(|d| d != self.own.as_bytes()) { Err(Refusal::Replaced) } else { Ok(()) }
    }
}
impl Drop for Turn {
    fn drop(&mut self) {
        if self.check().is_ok() {
            let _ = fs::remove_file(&self.file);
        }
    }
}
