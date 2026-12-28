//! A real Gitea, only for one test. Needs the program in `LGTM_GITEA`. The image for the tests has one, see README.md.
#![allow(dead_code, reason = "every test uses another part of it")]

use base64::{Engine, engine::general_purpose::STANDARD};
use lgtm_notifier::{authorities::Authorities, http::Client};
use serde_json::{Value, json};
use std::{
    env, fs,
    net::TcpListener,
    path::PathBuf,
    process::{Child, Command, Stdio},
    thread::sleep,
    time::Duration,
};
use ureq::http::Method;

const PASSWORD: &str = "only-for-this-test";

/// In a folder of its own, with an admin, someone without admin rights, one repository and one pull request.
pub struct ThrowawayGitea {
    folder: PathBuf,
    process: Child,
    pub base: String,
    pub client: Client,
}
impl Drop for ThrowawayGitea {
    fn drop(&mut self) {
        let _ = self.process.kill();
        let _ = self.process.wait();
        let _ = fs::remove_dir_all(&self.folder);
    }
}
impl ThrowawayGitea {
    pub fn start(name: &str) -> Self {
        let program = env::var("LGTM_GITEA").expect("LGTM_GITEA");
        let port = TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap().port();
        let (folder, base) = (env::temp_dir().join(format!("lgtm-{name}-{}", std::process::id())), format!("http://127.0.0.1:{port}"));
        fs::create_dir_all(&folder).unwrap();
        let (path, ini) = (folder.display(), folder.join("app.ini"));
        // The container for the tests has only root.
        let text = format!(
            "RUN_MODE = prod\nI_AM_BEING_UNSAFE_RUNNING_AS_ROOT = true\nWORK_PATH = {path}\n[server]\nHTTP_ADDR = 127.0.0.1\nHTTP_PORT = {port}\nROOT_URL = {base}/\n\
             DISABLE_SSH = true\nOFFLINE_MODE = true\n[database]\nDB_TYPE = sqlite3\nPATH = {path}/gitea.db\n[security]\nINSTALL_LOCK = true\n[service]\nREQUIRE_SIGNIN_VIEW = true\n"
        );
        fs::write(&ini, text).unwrap();
        let command = |arguments: &[&str]| {
            let mut c = Command::new(&program);
            c.args(arguments).arg("--config").arg(&ini).current_dir(&folder).env("GITEA_WORK_DIR", &folder).env("HOME", &folder);
            c.stdout(Stdio::null()).stderr(Stdio::null());
            c
        };
        let process = command(&["web"]).spawn().unwrap();
        let client = Client::new(&base, &Authorities::usual(), |_| None).unwrap();
        let g = Self { folder: folder.clone(), process, base, client };
        assert!(eventually(120, || g.client.get("/api/healthz", &[]).is_ok_and(|a| a.status == 200)), "Gitea does not start");
        let user = ["admin", "user", "create", "--username", "dom", "--password", PASSWORD, "--email", "dom@example.invalid", "--admin", "--must-change-password=false"];
        assert!(command(&user).status().unwrap().success());
        g.perform("POST", "user/repos", json!({"name": "a", "auto_init": true, "private": true, "default_branch": "main"}));
        g.perform("POST", "repos/dom/a/branch_protections", json!({"rule_name": "main", "enable_status_check": true, "status_check_contexts": ["ci"]}));
        g.perform("POST", "repos/dom/a/contents/x.txt", json!({"content": "eA==", "message": "x", "branch": "main", "new_branch": "b"}));
        g.perform("POST", "repos/dom/a/pulls", json!({"title": "feat: x", "head": "b", "base": "main"}));
        for name in ["leo", "mia"] {
            g.perform("POST", "admin/users", json!({"username": name, "email": format!("{name}@example.invalid"), "password": PASSWORD, "must_change_password": false}));
            g.perform("PUT", &format!("repos/dom/a/collaborators/{name}"), json!({"permission": "write"}));
        }
        g
    }
    /// With everything `user` may do.
    pub fn ask(&self, user: &str, method: &str, path: &str, body: Value) -> (u16, Value) {
        let authorization = format!("Basic {}", STANDARD.encode(format!("{user}:{PASSWORD}")));
        let body = (!body.is_null()).then(|| body.to_string());
        let headers = [("Authorization", authorization.as_str()), ("Content-Type", "application/json")];
        let a = self.client.send(Method::from_bytes(method.as_bytes()).unwrap(), &format!("/api/v1/{path}"), &headers, body.as_ref().map(String::as_bytes)).unwrap();
        (a.status, serde_json::from_slice(&a.body).unwrap_or(Value::Null))
    }
    pub fn perform_as(&self, user: &str, method: &str, path: &str, body: Value) -> Value {
        let (code, answer) = self.ask(user, method, path, body);
        assert_eq!(code / 100, 2, "{method} {path}: {code} {answer}");
        answer
    }
    pub fn perform(&self, method: &str, path: &str, body: Value) -> Value {
        self.perform_as("dom", method, path, body)
    }
    pub fn token(&self, name: &str, scopes: &[&str]) -> String {
        self.perform_as("leo", "POST", "users/leo/tokens", json!({"name": name, "scopes": scopes}))["sha1"].as_str().unwrap().to_owned()
    }
}
/// Four times a second.
pub fn eventually(times: usize, mut done: impl FnMut() -> bool) -> bool {
    (0..times).any(|_| {
        let is_done = done();
        if !is_done {
            sleep(Duration::from_millis(250));
        }
        is_done
    })
}
