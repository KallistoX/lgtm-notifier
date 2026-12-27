//! `lgtm-notifier pair` against a relay in this process. The app is played by hand: it only gets what is on the screen.

#[path = "common/mailbox.rs"]
mod mailbox;
#[path = "common/net.rs"]
mod net;

use lgtm_notifier::{
    authorities::Authorities,
    config::{Config, NtfyOptions},
    http::Client,
    keys::{base64url, random},
    pair::{Pair, Refusal, Screen},
    pairing::{Paired, seal},
    problem::Problem,
    relay::RelayError,
    secret_files::SecretFile,
    server::Server as Address,
    setup_code::{DeliveryAddress, SetupCode},
};
use mailbox::Mailboxes;
use net::{Reply, Request, Server, answering, authority, certificate, reply, trusting};
use serde_json::{Value, json};
use std::{
    fs,
    io::{BufRead, BufReader},
    os::unix::fs::PermissionsExt,
    path::PathBuf,
    process::{Command, Stdio},
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, Ordering},
        mpsc,
    },
    thread,
    time::{Duration, Instant},
};
use ureq::http::Method;

/// What an app that gets it wrong makes of the line.
type Sealing = Box<dyn Fn(&str) -> Vec<u8>>;
/// Instead of the mailboxes, as long as there is one.
type Instead = Box<dyn FnMut(&Request) -> Option<Reply> + Send>;

struct Rig {
    folder: PathBuf,
    relay: Server,
    boxes: Arc<Mutex<Mailboxes>>,
    instead: Arc<Mutex<Option<Instead>>>,
    authorities: Authorities,
    ca: PathBuf,
    config: Config,
}
impl Drop for Rig {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.folder);
    }
}
impl Rig {
    fn new() -> Self {
        let folder = std::env::temp_dir().join(format!("lgtm-{}", base64url(random::<9>())));
        for f in ["secrets", "state"] {
            fs::create_dir_all(folder.join(f)).unwrap();
        }
        let ca = authority();
        let own = certificate("localhost", true, Some(false), net::VALID, Some(&ca));
        let boxes = Arc::new(Mutex::new(Mailboxes::default()));
        let instead: Arc<Mutex<Option<Instead>>> = Arc::default();
        let (b, i) = (boxes.clone(), instead.clone());
        let relay = answering(Some(&own), move |r| {
            assert_eq!(r.path, "/v1/pairing");
            let first = i.lock().unwrap().as_mut().and_then(|f| f(r));
            first.unwrap_or_else(|| b.lock().unwrap().answer(r))
        });
        let config = Config {
            interval: 60,
            internal_address: None,
            ca_file: None,
            relay: Address::parse(&format!("localhost:{}", relay.port)).unwrap(),
            secrets: folder.join("secrets"),
            state: folder.join("state"),
            ntfy: NtfyOptions::default(),
        };
        let file = folder.join("ca.crt");
        fs::write(&file, net::pem(&ca)).unwrap();
        Self { folder, relay, boxes, instead, authorities: trusting(&ca), ca: file, config }
    }
    fn answer_first(&self, f: impl FnMut(&Request) -> Option<Reply> + Send + 'static) {
        *self.instead.lock().unwrap() = Some(Box::new(f));
    }
    fn asked(&self, method: &str) -> usize {
        self.relay.requests().iter().filter(|r| r.method == method).count()
    }
    fn paired(&self) -> Option<Paired> {
        Paired::read(&self.config.state)
    }

    /// Runs it in a thread. `during` gets the line from the screen and may press Ctrl+C.
    fn pair(&self, screen: Screen, during: impl FnOnce(&str, &AtomicBool)) -> (Result<String, Refusal>, String) {
        let (stop, (told, heard)) = (AtomicBool::new(false), mpsc::channel());
        let printed = Mutex::new(String::new());
        let result = thread::scope(|s| {
            let command = s.spawn(|| {
                let told = told;
                let print = |t: &str| {
                    printed.lock().unwrap().push_str(&format!("{t}\n"));
                    if t.starts_with("lgtm-notifier://") {
                        told.send(t.to_owned()).unwrap();
                    }
                };
                let interval = Duration::from_millis(20);
                Pair { config: &self.config, authorities: &self.authorities, environment: |_| None, print: &print, screen, stop: &stop, interval }.run()
            });
            if let Ok(line) = heard.recv() {
                // A failed check in there has to end the command as well.
                let end = Stop(&stop);
                during(&line, &stop);
                std::mem::forget(end);
            }
            command.join().unwrap()
        });
        (result.map(|g| g.base), printed.into_inner().unwrap())
    }
    /// What the app does. Returns the status.
    fn put(&self, line: &str, sealed: &[u8]) -> u16 {
        let key: [u8; 32] = lgtm_notifier::keys::from_base64url(line.rsplit('/').next().unwrap()).unwrap().try_into().unwrap();
        let mailbox = base64url(lgtm_notifier::keys::sha256(&[b"push-relay/v1/pairing\0", &key[..]].concat()));
        let c = Client::new(&self.config.relay.base, &self.authorities, |_| None).unwrap();
        let headers = [("Authorization", format!("Bearer prm_{mailbox}"))];
        c.send(Method::PUT, "/v1/pairing", &headers.each_ref().map(|(k, v)| (*k, v.as_str())), Some(sealed)).unwrap().status
    }
    fn hand_over(&self, line: &str, c: &SetupCode) {
        assert_eq!(self.put(line, &seal(&c.text(), line).unwrap()), 204);
    }
}
struct Stop<'a>(&'a AtomicBool);
impl Drop for Stop<'_> {
    fn drop(&mut self) {
        self.0.store(true, Ordering::Relaxed);
    }
}
fn code(gitea: &str) -> SetupCode {
    let address = DeliveryAddress::parse(&format!("pra_{}", base64url(random::<32>()))).unwrap();
    SetupCode { relay: "push.test".into(), gitea: gitea.into(), address, slot_key: random(), verify_key: random() }
}
fn until(what: impl Fn() -> bool) {
    let end = Instant::now() + Duration::from_secs(20);
    while !what() {
        assert!(Instant::now() < end, "that never happened");
        thread::sleep(Duration::from_millis(5));
    }
}

/// The relay itself has to pass them as well.
#[test]
fn the_mailboxes_are_like_the_real_ones() {
    let file = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../Tests/LGTMCoreTests/Samples/pairing.json");
    let all: Value = serde_json::from_slice(&fs::read(file).unwrap()).unwrap();
    let sequences = all["sequences"].as_array().unwrap();
    assert!(sequences.len() > 5);
    for q in sequences {
        let mut boxes = Mailboxes::default();
        for (n, step) in q["steps"].as_array().unwrap().iter().enumerate() {
            let at = format!("{}, step {}", q["name"], n + 1);
            boxes.skipped += step["after"].as_u64().unwrap_or(0);
            let (method, body) = (step["do"].as_str().unwrap(), step["body"].as_str().unwrap_or(""));
            let r = Request::made(method, "/v1/pairing", all["credential"].as_str().unwrap(), body);
            let a = boxes.answer(&r);
            assert_eq!(u64::from(a.status), step["status"].as_u64().unwrap(), "{at}");
            let content = serde_json::from_slice(&a.body).unwrap_or(Value::Null);
            assert_eq!((&content["error"], &content["expires_in"]), (&step["error"], &step["expires_in"]), "{at}");
            if let Some(wanted) = step["returns"].as_str() {
                assert_eq!(a.body, wanted.as_bytes(), "{at}");
            }
        }
    }
}

#[test]
fn a_longer_interval_takes_longer() {
    let mut r = Rig::new();
    r.config.interval = 90;
    let (result, printed) = r.pair(Screen::Terminal { size: Some((80, 24)) }, |line, _| r.hand_over(line, &code("git.example")));
    assert!(result.is_ok() && printed.matches("It takes up to 2 minutes").count() == 1 && printed.contains("After that it takes up to 2 minutes"), "{printed}");
}

#[test]
fn connected() {
    let r = Rig::new();
    let c = code("Git.Example:8443");
    let (result, printed) = r.pair(Screen::Terminal { size: Some((80, 24)) }, |line, _| {
        // Whoever scans it takes a moment.
        until(|| r.asked("GET") > 2);
        r.hand_over(line, &c);
    });
    assert_eq!(result.as_deref(), Ok("https://git.example:8443"));
    let p = r.paired().unwrap();
    assert!(p.code == c && p.mark.len() == 43);
    let file = r.config.state.join("setup-code");
    assert_eq!(fs::metadata(&file).unwrap().permissions().mode() & 0o777, 0o600);
    // Nothing else is left, and the memory of the running notifier was not touched.
    assert_eq!(fs::read_dir(&r.config.state).unwrap().count(), 1);
    assert!(printed.contains("Connected to https://git.example:8443.") && printed.contains("Delete the token"));
    // Otherwise someone closes LGTM too early and thinks that it did not work.
    assert!(printed.contains("After that it takes about a minute") && printed.contains("Leave LGTM open. It takes about a minute"));
    // The mailbox stays as it is, so that a second phone hears that it was too late.
    assert_eq!(r.asked("DELETE"), 0);
    // Not even whoever started it gets to see the setup code.
    assert!(!printed.contains(&c.text()) && !printed.contains(&p.mark) && !printed.contains("prm_"));
}

#[test]
fn what_fits_on_the_screen() {
    let r = Rig::new();
    let shown = |screen| {
        let (result, printed) = r.pair(screen, |_, stop| stop.store(true, Ordering::Relaxed));
        assert_eq!(result, Err(Refusal::Cancelled));
        assert!(printed.lines().any(|l| l.starts_with("lgtm-notifier://pair/1/")), "{printed}");
        (printed.contains('▀'), printed.contains('\x1b'))
    };
    let window = |columns, rows| Screen::Terminal { size: Some((columns, rows)) };
    for (screen, expected) in [
        (window(80, 24), (true, true)),
        (window(80, 23), (false, false)),
        (window(40, 60), (false, false)),
        // The line needs two lines there.
        (window(41, 25), (true, true)),
        (window(41, 24), (false, false)),
        (Screen::Terminal { size: None }, (true, true)),
        (Screen::Pipe, (true, false)),
    ] {
        assert_eq!(shown(screen), expected, "{screen:?}");
    }
    let (_, printed) = r.pair(window(80, 20), |_, stop| stop.store(true, Ordering::Relaxed));
    assert!(printed.contains("too small") && printed.contains("41 columns wide and 24 rows high"));
}

// MARK: Before there is a QR code

#[test]
fn the_file_comes_first() {
    let r = Rig::new();
    let file = r.config.secrets.join("setup-code");
    let refused = || {
        let (result, printed) = r.pair(Screen::Pipe, |_, _| panic!("no QR code expected"));
        assert!(printed.is_empty() && r.relay.seen().is_empty());
        result
    };
    // Also if it is of no use.
    fs::write(&file, "nonsense").unwrap();
    assert_eq!(refused(), Err(Refusal::FileInTheWay(SecretFile::SetupCode)));
    assert!(Refusal::FileInTheWay(SecretFile::SetupCode).text().contains("secrets/setup-code"));
    fs::remove_file(&file).unwrap();
    fs::create_dir(&file).unwrap();
    assert_eq!(refused(), Err(Refusal::FileInTheWay(SecretFile::SetupCode)));
    fs::remove_dir(&file).unwrap();
    let ntfy = r.config.secrets.join("ntfy-url");
    fs::write(&ntfy, "https://ntfy.sh/a").unwrap();
    assert_eq!(refused(), Err(Refusal::FileInTheWay(SecretFile::NtfyUrl)));
    fs::remove_file(ntfy).unwrap();
    // An empty one does not count.
    fs::write(&file, " \n").unwrap();
    assert!(r.pair(Screen::Pipe, |line, _| r.hand_over(line, &code("git.example"))).0.is_ok());
}

#[test]
fn nowhere_to_store_it() {
    let mut r = Rig::new();
    r.config.state = r.folder.join("missing");
    assert_eq!(r.pair(Screen::Pipe, |_, _| panic!("no QR code expected")).0, Err(Refusal::Problem(Problem::StateFolder)));
    assert!(r.relay.seen().is_empty());
}

#[test]
fn no_qr_code_without_a_mailbox() {
    let r = Rig::new();
    for (answer, why, text) in [
        (Reply::default(), RelayError::Unreachable, "Cannot reach the relay"),
        (reply(429, r#"{"error":"rate_limited"}"#).with("Retry-After", 1500), RelayError::RateLimited { after: Some(1500) }, "in 25 minutes"),
        (reply(429, r#"{"error":"rate_limited"}"#), RelayError::RateLimited { after: None }, "in 1 minute."),
        (reply(500, r#"{"error":"internal"}"#), RelayError::Outage, "Try again later"),
        (reply(201, "?"), RelayError::Unreadable, "Try again later"),
    ] {
        r.answer_first(move |_| Some(answer.clone()));
        let (result, printed) = r.pair(Screen::Pipe, |_, _| panic!("no QR code expected"));
        assert_eq!(result, Err(Refusal::Relay(why)));
        assert!(printed.is_empty() && Refusal::Relay(why).text().contains(text));
    }
}

// MARK: While it waits

#[test]
fn nonsense_changes_nothing() {
    let r = Rig::new();
    let old = code("git.example");
    assert!(r.pair(Screen::Pipe, |line, _| r.hand_over(line, &old)).0.is_ok());
    let before = fs::read(r.config.state.join("setup-code")).unwrap();
    let mut no_address = code("");
    no_address.gitea = "http://git.example".into();
    let mut sealed: Vec<Sealing> = vec![Box::new(|_| b"nonsense".to_vec()), Box::new(|_| vec![9; 4000]), Box::new(|l| seal("hello", l).unwrap())];
    sealed.push(Box::new(move |l| seal(&no_address.text(), l).unwrap()));
    sealed.push(Box::new(|l| {
        let mut d = seal(&code("git.example").text(), l).unwrap();
        *d.last_mut().unwrap() ^= 1;
        d
    }));
    for s in sealed {
        let (result, _) = r.pair(Screen::Pipe, |line, _| assert_eq!(r.put(line, &s(line)), 204));
        assert_eq!(result, Err(Refusal::NoSetupCode));
        assert_eq!(fs::read(r.config.state.join("setup-code")).unwrap(), before);
    }
}

#[test]
fn the_relay_starts_again_in_between() {
    let r = Rig::new();
    let (result, _) = r.pair(Screen::Pipe, |line, _| {
        until(|| r.asked("GET") > 1);
        r.boxes.lock().unwrap().forget();
        until(|| r.asked("POST") > 1);
        // The QR code is still the same.
        r.hand_over(line, &code("git.example"));
    });
    assert!(result.is_ok());
}

#[test]
fn the_relay_is_gone_for_a_while() {
    let r = Rig::new();
    let (result, printed) = r.pair(Screen::Pipe, |line, _| {
        let mut left = 3;
        r.answer_first(move |_| {
            left -= 1;
            (left >= 0).then(Reply::default)
        });
        let before = r.asked("GET");
        until(|| r.asked("GET") > before + 4);
        r.hand_over(line, &code("git.example"));
    });
    assert!(result.is_ok());
    // Once is enough.
    assert_eq!(printed.matches("Still trying").count(), 1);
}

#[test]
fn the_time_is_up() {
    // Seen from here it is over after a second, but the relay still has the mailbox. It must not take anything any more.
    let r = Rig::new();
    let boxes = r.boxes.clone();
    r.answer_first(move |q| {
        (q.method == "POST").then(|| {
            boxes.lock().unwrap().answer(q);
            reply(201, json!({"expires_in": 1}).to_string())
        })
    });
    let (began, mut line) = (Instant::now(), String::new());
    assert_eq!(r.pair(Screen::Pipe, |l, _| line = l.to_owned()).0, Err(Refusal::Expired));
    assert!((1..5).contains(&began.elapsed().as_secs()));
    assert_eq!((r.asked("POST"), r.asked("DELETE"), r.put(&line, b"x")), (1, 1, 410));
    assert!(r.paired().is_none() && fs::read_dir(&r.config.state).unwrap().count() == 0);

    // The usual case: both agree. Opening it again would start another ten minutes.
    let r = Rig::new();
    r.answer_first(|q| Some(if q.method == "POST" { reply(201, json!({"expires_in": 0}).to_string()) } else { reply(410, r#"{"error":"unknown_pairing"}"#) }));
    assert_eq!((r.pair(Screen::Pipe, |_, _| {}).0, r.asked("POST")), (Err(Refusal::Expired), 1));

    // Cancelled by someone else who has the QR code.
    let r = Rig::new();
    let mut opened = false;
    r.answer_first(move |q| {
        let first = q.method == "POST" && !std::mem::replace(&mut opened, true);
        (!first).then(|| reply(410, r#"{"error":"unknown_pairing"}"#))
    });
    assert_eq!((r.pair(Screen::Pipe, |_, _| {}).0, r.asked("POST")), (Err(Refusal::Expired), 2));
}

#[test]
fn what_arrived_at_the_last_moment_counts() {
    let r = Rig::new();
    let sealed: Arc<Mutex<Option<Vec<u8>>>> = Arc::default();
    let s = sealed.clone();
    let mut opened = false;
    // Seen from here the time is over at once.
    r.answer_first(move |q| match q.method.as_str() {
        "POST" if !std::mem::replace(&mut opened, true) => Some(reply(201, json!({"expires_in": 0}).to_string())),
        // It does not answer until the app was there.
        "GET" => Some(s.lock().unwrap().clone().map_or_else(Reply::default, |d| reply(200, d))),
        _ => None,
    });
    let (result, _) = r.pair(Screen::Pipe, |line, _| {
        until(|| r.asked("GET") > 1);
        *sealed.lock().unwrap() = seal(&code("git.example").text(), line);
    });
    assert!(result.is_ok());
}

#[test]
fn the_newest_one_counts() {
    let r = Rig::new();
    let (first, second) = thread::scope(|s| {
        let (told, heard) = mpsc::channel();
        let first = s.spawn(|| r.pair(Screen::Pipe, move |line, _| told.send(line.to_owned()).unwrap()).0);
        let old = heard.recv().unwrap();
        let second = r.pair(Screen::Pipe, |line, _| {
            // The other one stops, and nobody can use its QR code any more.
            until(|| r.asked("DELETE") == 1);
            assert_eq!(r.put(&old, b"x"), 410);
            r.hand_over(line, &code("git.example"));
        });
        (first.join().unwrap(), second.0)
    });
    assert_eq!((first, second.is_ok()), (Err(Refusal::Replaced), true));
    assert_eq!(fs::read_dir(&r.config.state).unwrap().count(), 1);
}

#[test]
fn cancelled() {
    let r = Rig::new();
    let (result, _) = r.pair(Screen::Pipe, |_, stop| stop.store(true, Ordering::Relaxed));
    assert_eq!((result, r.asked("DELETE")), (Err(Refusal::Cancelled), 1));
    // Something arrived in the same moment. Whoever cancels does not want it, and may have a reason.
    r.answer_first(|q| (q.method == "DELETE").then(|| reply(409, r#"{"error":"pairing_used"}"#)));
    let (result, _) = r.pair(Screen::Pipe, |_, stop| stop.store(true, Ordering::Relaxed));
    assert_eq!(result, Err(Refusal::CancelledTooLate));
    assert!(r.paired().is_none());
}

// MARK: The program itself

/// With real signals, and with the settings from the environment.
#[test]
fn a_real_ctrl_c() {
    let r = Rig::new();
    let start = || {
        let mut c = Command::new(env!("CARGO_BIN_EXE_lgtm-notifier"));
        c.arg("pair").env("RELAY", &r.config.relay.display).env("CA_FILE", &r.ca).env("SECRETS_FOLDER", &r.config.secrets).env("STATE_FOLDER", &r.config.state);
        let mut child = c.stdout(Stdio::piped()).spawn().unwrap();
        let mut output = BufReader::new(child.stdout.take().unwrap()).lines().map(Result::unwrap);
        let line = output.find(|l| l.starts_with("lgtm-notifier://pair/1/")).unwrap();
        (child, output, line)
    };
    for signal in ["INT", "TERM", "HUP"] {
        let before = r.asked("DELETE");
        let (mut child, output, line) = start();
        assert!(Command::new("kill").args([&format!("-{signal}"), &child.id().to_string()]).status().unwrap().success());
        assert_eq!(child.wait().unwrap().code(), Some(1), "{signal}");
        assert!(output.last().unwrap().contains("Cancelled."));
        assert_eq!((r.asked("DELETE"), r.put(&line, b"x")), (before + 1, 410));
    }
    let (mut child, output, line) = start();
    r.hand_over(&line, &code("git.example"));
    assert_eq!(child.wait().unwrap().code(), Some(0));
    assert!(output.collect::<String>().contains("Connected to https://git.example."));
}
