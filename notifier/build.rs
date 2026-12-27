//! The version is in one place only, and until the old notifier in Swift is gone that is its file.
use std::{env, fs, path::Path};

fn main() {
    let file = Path::new(&env::var("CARGO_MANIFEST_DIR").unwrap()).join("../Sources/LGTMNotifier/Version.swift");
    println!("cargo:rerun-if-changed={}", file.display());
    let text = fs::read_to_string(&file).unwrap_or_else(|e| panic!("{}: {e}", file.display()));
    let version = text.split('"').nth(1).expect("no version in quotes");
    assert!(version.split('.').count() == 3 && version.split('.').all(|n| n.parse::<u32>().is_ok()), "not a version: {version}");
    println!("cargo:rustc-env=NOTIFIER_VERSION={version}");
}
