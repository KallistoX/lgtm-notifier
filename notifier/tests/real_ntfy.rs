//! What only a real ntfy can show: whether it understands what the notifier sends, who may send, and what it answers if not. Gitea is made up.
//!
//! Needs a ntfy to start: `LGTM_NTFY=/usr/local/bin/ntfy cargo test --test real_ntfy -- --ignored`. The image for the tests has one, see README.md.

#[path = "common/gitea.rs"]
mod fake;
#[path = "common/net.rs"]
mod net;

use fake::{pulls, repo};
use lgtm_notifier::{
    config::Config,
    date::Date,
    http::Client,
    keys::{base64_standard, base64url, random},
    memory::Keeper,
    notifier::Notifier,
};
use net::{Certificate, answering, authority, certificate, trusting};
use serde_json::Value;
use std::{
    env, fs,
    net::TcpListener,
    path::PathBuf,
    process::{Child, Command, Stdio},
    rc::Rc,
    sync::{Arc, Mutex},
    thread::sleep,
    time::Duration,
};

const PASSWORD: &str = "only: for this test";

/// With accounts, where nobody may do anything without one.
struct ThrowawayNtfy {
    folder: PathBuf,
    port: u16,
    process: Option<Child>,
    ca: Certificate,
    client: Client,
}
impl Drop for ThrowawayNtfy {
    fn drop(&mut self) {
        self.stop();
        let _ = fs::remove_dir_all(&self.folder);
    }
}
impl ThrowawayNtfy {
    fn new() -> Self {
        let folder = env::temp_dir().join(format!("lgtm-ntfy-{}", base64url(random::<9>())));
        fs::create_dir_all(&folder).unwrap();
        let port = TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap().port();
        let ca = authority();
        let own = certificate("localhost", true, Some(false), net::VALID, Some(&ca));
        fs::write(folder.join("own.crt"), net::pem(&own)).unwrap();
        fs::write(folder.join("own.key"), net::key_pem(&own)).unwrap();
        let f = folder.display();
        let settings = format!(
            "base-url: https://localhost:{port}\nlisten-http: '-'\nlisten-https: 127.0.0.1:{port}\ncert-file: {f}/own.crt\nkey-file: {f}/own.key\n\
             cache-file: {f}/cache.db\nauth-file: {f}/auth.db\nauth-default-access: deny-all\n"
        );
        fs::write(folder.join("server.yml"), settings).unwrap();
        let client = Client::new(&format!("https://localhost:{port}"), &trusting(&ca), |_| None).unwrap();
        let mut n = Self { folder, port, process: None, ca, client };
        n.start();
        n.command(&["user"], &["add", "--role=admin", "reader"]);
        n
    }
    fn program() -> Command {
        let mut c = Command::new(env::var("LGTM_NTFY").expect("LGTM_NTFY"));
        c.stderr(Stdio::null()).stdin(Stdio::null()).env("NTFY_PASSWORD", PASSWORD);
        c
    }
    fn start(&mut self) {
        self.process = Some(Self::program().args(["serve", "--config"]).arg(self.folder.join("server.yml")).stdout(Stdio::null()).spawn().unwrap());
        let is_up = (0..80).any(|_| {
            sleep(Duration::from_millis(100));
            self.client.get("/v1/health", &[]).is_ok_and(|a| a.status == 200)
        });
        assert!(is_up, "ntfy does not start");
    }
    fn stop(&mut self) {
        if let Some(mut p) = self.process.take() {
            let _ = p.kill();
            let _ = p.wait();
        }
    }
    /// What the person who runs the server types.
    fn command(&self, group: &[&str], arguments: &[&str]) -> String {
        let o = Self::program().args(group).arg("--config").arg(self.folder.join("server.yml")).args(arguments).stderr(Stdio::piped()).output().unwrap();
        let said = format!("{}{}", String::from_utf8_lossy(&o.stdout), String::from_utf8_lossy(&o.stderr));
        assert!(o.status.success(), "{group:?} {said}");
        said
    }
    fn token(&self, user: &str) -> String {
        let said = self.command(&["token"], &["add", user]);
        said.split(|c: char| !c.is_ascii_alphanumeric() && c != '_').find(|w| w.starts_with("tk_")).expect("a token").to_owned()
    }
    /// Everything that is in the topic, as the app of ntfy gets it.
    fn messages(&self, topic: &str) -> Vec<Value> {
        let authorization = format!("Basic {}", base64_standard(format!("reader:{PASSWORD}").as_bytes()));
        let a = self.client.get(&format!("/{topic}/json?poll=1"), &[("Authorization", &authorization)]).unwrap();
        assert_eq!(a.status, 200);
        a.body.split(|b| *b == b'\n').filter(|l| !l.is_empty()).map(|l| serde_json::from_slice(l).unwrap()).collect()
    }
}

#[test]
#[ignore = "needs a real ntfy"]
fn a_real_ntfy_takes_it() {
    let mut ntfy = ThrowawayNtfy::new();
    let world = Arc::new(Mutex::new(fake::Gitea::new([("a/b", repo(vec![]))])));
    let w = world.clone();
    let gitea = answering(Some(&certificate("localhost", true, Some(false), net::VALID, Some(&ntfy.ca))), move |q| w.lock().unwrap().answer(q));
    let (secrets, state) = (ntfy.folder.join("secrets"), ntfy.folder.join("state"));
    fs::create_dir(&secrets).unwrap();
    fs::create_dir(&state).unwrap();
    let write = |name: &str, text: &str| fs::write(secrets.join(name), text).unwrap();
    write("gitea-token", "good");
    let topic = |name: &str| format!("https://localhost:{}/{name}", ntfy.port);
    write("ntfy-url", &topic("pulls"));

    let set = [
        ("GITEA_URL", format!("https://localhost:{}", gitea.port)),
        ("DETAILS", "full".into()),
        ("SECRETS_FOLDER", secrets.display().to_string()),
        ("STATE_FOLDER", state.display().to_string()),
    ];
    let config = Config::read(|n| set.iter().find(|(k, _)| *k == n).map(|(_, v)| v.clone())).unwrap();
    let log = Arc::new(Mutex::new(String::new()));
    let l = log.clone();
    let mut n = Notifier::new(config, trusting(&ntfy.ca), |_| None, Rc::new(move |t: &str| *l.lock().unwrap() += &format!("{t}\n")), "1", Duration::ZERO);
    let mut now = Date::now();
    let mut rounds = |count: usize| {
        for _ in 0..count {
            now = now + 60.0;
            n.round(now);
        }
        Keeper::read(&state).and_then(|m| m.healthy_until).is_some_and(|t| t > now)
    };
    let said = || std::mem::take(&mut *log.lock().unwrap());
    let title = |m: &Value| m["title"].as_str().unwrap().to_owned();

    // Without a login, with one that does not exist, and with one that may only read.
    ntfy.command(&["user"], &["add", "phil"]);
    ntfy.command(&["access"], &["phil", "pulls", "read-only"]);
    let token = ntfy.token("phil");
    for login in ["", "tk_aaaaaaaaaaaaaaaaaaaaaaaaaaaaa", "phil:wrong", &token] {
        write("ntfy-token", login);
        assert!(!rounds(1));
        let said = said();
        // The next ones are the same problem, so it is not said again.
        assert!(!login.is_empty() || said.contains("ntfy does not let the notifier send"), "{said}");
        assert!(ntfy.messages("pulls").is_empty());
    }

    // Enough to send, but not to read.
    ntfy.command(&["access"], &["phil", "pulls", "write-only"]);
    assert!(rounds(60));
    assert!(said().contains("Works again."));
    assert_eq!(ntfy.messages("pulls").iter().map(title).collect::<Vec<_>>(), ["ntfy works", "Notifications ready"]);

    // With name and password, and a title so long that ntfy would make a file of it.
    write("ntfy-token", &format!("phil:{PASSWORD}"));
    let mut long = pulls(1..=1);
    long[0]["title"] = "ä \"quoted\" 👩‍🚀 ".repeat(400).into();
    world.lock().unwrap().repo("a/b").pulls = long;
    assert!(rounds(2));
    let all = ntfy.messages("pulls");
    let m = all.last().unwrap();
    assert_eq!((all.len(), title(m)), (3, "Ready to merge: a/b#1".into()));
    assert!(m["message"].as_str().unwrap().ends_with("…\nChecks passed") && m["attachment"].is_null());
    assert_eq!(m["click"], format!("https://localhost:{}/a/b/pulls/1", gitea.port));
    // Two about the same thing belong together. Not known to ntfy before 2.16, then it ignores that.
    assert!(m["sequence_id"].as_str().is_some_and(|s| s.len() == 43));

    // A name that ntfy needs itself.
    write("ntfy-url", &topic("docs"));
    assert!(!rounds(1));
    assert!(said().contains("some names are taken by ntfy itself"));

    // Down for a while.
    write("ntfy-url", &topic("pulls"));
    assert!(rounds(61));
    said();
    ntfy.stop();
    world.lock().unwrap().repo("a/b").pulls = pulls(1..=2);
    rounds(3);
    assert!(said().contains("Cannot send through ntfy ("));
    ntfy.start();
    assert!(rounds(20));
    assert_eq!(title(ntfy.messages("pulls").last().unwrap()), "Ready to merge: a/b#2");
}
