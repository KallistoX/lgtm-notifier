//! What has to survive a restart. The Swift notifier reads and writes the same file, so that people can go back to it. It drops a whole part if one of the
//! fields it knows is missing there. New fields need `#[serde(default)]`, otherwise a file from an older version could no longer be read.

use crate::{date::Date, json, keys::SenderKey, renamed::Meant};
use serde::{Deserialize, Serialize, de::DeserializeOwned};
use serde_json::Value;
use std::{
    collections::{BTreeMap, BTreeSet},
    fs::{self, OpenOptions, Permissions},
    io::{self, Write},
    os::unix::fs::{OpenOptionsExt, PermissionsExt},
    path::{Path, PathBuf},
};

#[derive(Clone, Debug, Default, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Memory {
    pub state: NotificationState,
    /// Whose pull requests `state` is about.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub account: Option<i64>,
    /// The notification about a token that does not work was sent. Only one, until it works again.
    pub access_reported: bool,
    /// The health check goes by this. `None`: someone has to do something.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub healthy_until: Option<Date>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub app: Option<AppMemory>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub ntfy: Option<NtfyMemory>,
    /// So that a choice for a repository stays when someone renames it.
    #[serde(skip_serializing_if = "Meant::is_empty")]
    pub repos: Meant,
}

/// What is known about each pull request and has already been sent.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct NotificationState {
    /// `None`: never compared yet. Whatever is there then counts as known.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last: Option<Date>,
    pub pulls: BTreeMap<String, Entry>,
    /// Repositories of which every open pull request was known, and wanted.
    pub complete: BTreeSet<String>,
    /// Where nobody knows what was there before: hidden, or not loaded the first time. "a", "a/b" or "a/b#1".
    pub unseen: BTreeSet<String>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Entry {
    pub sha: String,
    /// Since when this commit is known.
    pub since: Date,
    pub seen: Date,
    pub labels: Vec<String>,
    pub statuses: BTreeMap<String, Status>,
    /// Which reasons the settings allowed last time.
    pub allowed: BTreeSet<String>,
    /// Whether it carried a label for "merges on its own" last time.
    pub automatic: bool,
}

/// The empty braces and the `_0` are what Swift makes of it.
#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Status {
    /// Was there before and is not reported.
    Known {},
    /// Applies, but the delay is still running, or nobody has accepted the notification yet.
    Waiting {
        #[serde(rename = "_0")]
        since: Date,
    },
    Sent {},
}

/// Only for the way through LGTM. Belongs to one setup code.
#[derive(Clone, Debug, PartialEq, Serialize)]
pub struct AppMemory {
    /// `SetupCode::fingerprint`
    pub code: String,
    /// The app recognizes this notifier by it. Whoever loses it has to be accepted again in the app.
    pub key: SenderKey,
    /// The highest number of the settings so far. Someone could replay older ones.
    pub number: i64,
    /// "Notifications ready" was sent.
    pub welcomed: bool,
    /// The app was told that this notifier would like to take over.
    pub announced: bool,
}
impl AppMemory {
    pub fn new(code: String) -> Self {
        Self { code, key: SenderKey::new(), number: 0, welcomed: false, announced: false }
    }
}

/// Only for the way through ntfy. Belongs to one Gitea and one topic.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct NtfyMemory {
    pub gitea: String,
    /// `Topic::fingerprint`
    pub topic: String,
    /// Makes the values by which a notification replaces an earlier one.
    pub key: SenderKey,
    /// "Notifications ready" was sent.
    pub welcomed: bool,
    /// ntfy refused the last one, and it takes someone to change that.
    pub is_broken: bool,
    /// Something else is wrong right now.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub told: Option<Told>,
}
impl NtfyMemory {
    pub fn new(gitea: String, topic: String) -> Self {
        Self { gitea, topic, key: SenderKey::new(), welcomed: false, is_broken: false, told: None }
    }
}
#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
pub struct Told {
    pub since: Date,
    /// `None`: nobody has heard about it yet.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last: Option<Date>,
}

fn part<T: DeserializeOwned>(v: &Value) -> Option<T> {
    T::deserialize(v).ok()
}

impl Memory {
    /// One part that is damaged does not take the others with it.
    fn read(d: &[u8]) -> Option<Self> {
        let v: Value = serde_json::from_slice(d).ok().filter(Value::is_object)?;
        let app = &v["app"];
        Some(Self {
            state: part(&v["state"]).unwrap_or_default(),
            account: json::whole(&v["account"]),
            access_reported: v["accessReported"].as_bool().unwrap_or(false),
            healthy_until: part(&v["healthyUntil"]),
            app: json::text(&app["code"]).zip(part(&app["key"])).map(|(code, key)| AppMemory {
                code,
                key,
                number: json::whole(&app["number"]).unwrap_or(0),
                welcomed: app["welcomed"].as_bool().unwrap_or(false),
                announced: app["announced"].as_bool().unwrap_or(false),
            }),
            ntfy: part(&v["ntfy"]),
            repos: part(&v["repos"]).unwrap_or_default(),
        })
    }
}

/// Only the notifier may read it. First next to it and then renamed: A crash in between leaves the old one.
pub fn write_private(file: &Path, content: &[u8]) -> io::Result<()> {
    let mut new = file.as_os_str().to_owned();
    new.push(".new");
    let mut f = OpenOptions::new().write(true).create(true).truncate(true).mode(0o600).open(&new)?;
    // Left over from a crash, it could have other permissions.
    f.set_permissions(Permissions::from_mode(0o600))?;
    f.write_all(content)?;
    fs::rename(&new, file)
}

/// The one place that reads and writes the file.
pub struct Keeper {
    file: PathBuf,
    pub memory: Memory,
    written: Option<Vec<u8>>,
}

impl Keeper {
    pub fn new(folder: &Path) -> Self {
        Self { file: folder.join("state.json"), memory: Self::read(folder).unwrap_or_default(), written: None }
    }
    /// `None`: missing or unreadable. Then everything that is there now counts as known, and nobody gets a flood.
    pub fn read(folder: &Path) -> Option<Memory> {
        Memory::read(&fs::read(folder.join("state.json")).ok()?)
    }

    /// If it cannot be written, the change stays in memory anyway. Writes only if something is different from last time.
    pub fn change<T>(&mut self, f: impl FnOnce(&mut Memory) -> T) -> io::Result<T> {
        let result = f(&mut self.memory);
        let content = json::sorted(&self.memory);
        if self.written.as_ref() != Some(&content) {
            write_private(&self.file, &content)?;
            self.written = Some(content);
        }
        Ok(result)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    use std::os::unix::fs::MetadataExt;

    /// Gone again at the end of the test.
    struct Folder(PathBuf);
    impl Folder {
        fn new() -> Self {
            let f = std::env::temp_dir().join(format!("lgtm-{}", crate::keys::base64url(crate::keys::random::<9>())));
            fs::create_dir(&f).unwrap();
            Self(f)
        }
    }
    impl Drop for Folder {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    fn full() -> Memory {
        // Times with all the digits a clock gives.
        let entry = Entry {
            sha: "a".repeat(40),
            since: Date(819_720_200.123_456_7),
            seen: Date(819_720_260.0),
            labels: vec!["Kind/Bug".into(), "größer".into()],
            statuses: BTreeMap::from([("new".into(), Status::Sent {}), ("ready".into(), Status::Waiting { since: Date(819_720_200.000_000_1) }), ("red".into(), Status::Known {})]),
            allowed: BTreeSet::from(["ready".into()]),
            automatic: true,
        };
        Memory {
            state: NotificationState {
                last: Some(Date(819_720_260.987_654_3)),
                pulls: BTreeMap::from([("example/web#12".into(), entry)]),
                complete: BTreeSet::from(["example/web".into()]),
                unseen: BTreeSet::from(["example".into()]),
            },
            account: Some(7),
            access_reported: true,
            healthy_until: Some(Date(819_722_060.1)),
            app: Some(AppMemory { code: "c".into(), key: SenderKey::from_bytes([5; 32]), number: 4, welcomed: true, announced: true }),
            ntfy: Some(NtfyMemory { told: Some(Told { since: Date(819_720_200.5), last: None }), ..NtfyMemory::new("https://git.test".into(), "f".into()) }),
            repos: Meant { numbers: BTreeMap::from([("example/web".into(), 3)]), settings: "s".into() },
        }
    }

    #[test]
    fn a_restart_loses_nothing() {
        let f = Folder::new();
        let (mut k, full) = (Keeper::new(&f.0), full());
        assert_eq!(k.memory, Memory::default());
        k.change(|m| *m = full.clone()).unwrap();
        assert_eq!(Keeper::new(&f.0).memory, full);
    }

    /// A time off by one digit would look like another one.
    #[test]
    fn times_keep_every_digit() {
        for i in 0..20_000u64 {
            let t = Date(f64::from_bits(819_720_200.0f64.to_bits() + i * 104_729));
            let m = Memory { healthy_until: Some(t), ..Memory::default() };
            assert_eq!(Memory::read(&json::sorted(&m)).unwrap().healthy_until, Some(t));
        }
    }

    #[test]
    fn the_form_swift_expects() {
        let v: Value = serde_json::from_slice(&json::sorted(&full())).unwrap();
        let statuses = &v["state"]["pulls"]["example/web#12"]["statuses"];
        assert_eq!(*statuses, json!({"new": {"sent": {}}, "ready": {"waiting": {"_0": 819_720_200.000_000_1}}, "red": {"known": {}}}));
        assert_eq!(v["app"]["key"], json!({"key": crate::keys::base64_standard(&[5; 32])}));
        // Swift leaves out what is not there. `null` would work, too, but a comparison of two files would show it.
        assert_eq!(String::from_utf8(json::sorted(&Memory::default())).unwrap(), r#"{"accessReported":false,"state":{"complete":[],"pulls":{},"unseen":[]}}"#);
    }

    #[test]
    fn a_damaged_part_leaves_the_others() {
        let full = full();
        let whole: Value = serde_json::from_slice(&json::sorted(&full)).unwrap();
        let without = |path: &str, new: Value| {
            let mut v = whole.clone();
            *v.pointer_mut(path).unwrap() = new;
            Memory::read(v.to_string().as_bytes()).unwrap()
        };
        assert_eq!(without("/state/pulls/example~1web#12/since", json!("?")), Memory { state: NotificationState::default(), ..full.clone() });
        assert_eq!(without("/state", json!(null)), Memory { state: NotificationState::default(), ..full.clone() });
        assert_eq!(without("/app/key", json!({"key": "AAAA"})), Memory { app: None, ..full.clone() });
        assert_eq!(without("/ntfy/key", json!({"key": "AAAA"})), Memory { ntfy: None, ..full.clone() });
        assert_eq!(without("/repos/numbers/example~1web", json!("?")), Memory { repos: Meant::default(), ..full.clone() });
        assert_eq!(without("/app/number", json!("?")).app.unwrap().number, 0);
        // Written by a later version, or by an older one.
        let mut other = whole.clone();
        other["later"] = json!({"x": 1});
        other["app"]["later"] = json!(1);
        other["app"].as_object_mut().unwrap().remove("welcomed");
        let mut expected = full.clone();
        expected.app.as_mut().unwrap().welcomed = false;
        assert_eq!(Memory::read(other.to_string().as_bytes()), Some(expected));
        assert_eq!(without("/healthyUntil", json!("?")), Memory { healthy_until: None, ..full.clone() });
        assert_eq!(Memory::read(b"{}"), Some(Memory::default()));
        assert_eq!([&b"{"[..], b"", b"[]", b"7"].map(Memory::read), [None, None, None, None]);
    }

    #[test]
    fn a_broken_file_counts_as_none() {
        let f = Folder::new();
        fs::write(f.0.join("state.json"), "{").unwrap();
        assert!(Keeper::read(&f.0).is_none() && Keeper::new(&f.0).memory.state.last.is_none());
    }

    #[test]
    fn only_for_the_notifier_and_only_if_different() {
        let (f, file) = (Folder::new(), "state.json");
        fs::write(f.0.join("state.json.new"), "left over").unwrap();
        let mut k = Keeper::new(&f.0);
        k.change(|m| m.account = Some(1)).unwrap();
        let first = fs::metadata(f.0.join(file)).unwrap();
        assert_eq!(first.mode() & 0o777, 0o600);
        k.change(|m| m.account = Some(1)).unwrap();
        assert_eq!(fs::metadata(f.0.join(file)).unwrap().ino(), first.ino());
        k.change(|m| m.account = Some(2)).unwrap();
        assert_eq!(Keeper::read(&f.0).unwrap().account, Some(2));
        assert!(!f.0.join("state.json.new").exists());
    }

    #[test]
    fn a_change_that_cannot_be_written_stays_in_memory() {
        let f = Folder::new();
        let mut k = Keeper::new(&f.0.join("missing"));
        assert!(k.change(|m| m.account = Some(1)).is_err() && k.memory.account == Some(1));
        fs::create_dir(f.0.join("missing")).unwrap();
        k.change(|_| ()).unwrap();
        assert_eq!(Keeper::read(&f.0.join("missing")).unwrap().account, Some(1));
    }
}
