//! The version is in one place only, in a file with nothing else in it.
use std::{env, fs, path::Path};

fn main() {
    let file = Path::new(&env::var("CARGO_MANIFEST_DIR").unwrap()).join("VERSION");
    println!("cargo:rerun-if-changed={}", file.display());
    let text = fs::read_to_string(&file).unwrap_or_else(|e| panic!("{}: {e}", file.display()));
    let version = text.trim();
    assert!(version.split('.').count() == 3 && version.split('.').all(|n| n.parse::<u32>().is_ok()), "not a version: {version}");
    println!("cargo:rustc-env=NOTIFIER_VERSION={version}");
}
