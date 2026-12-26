//! The notifier in Rust. It can do everything, but the image still starts the one in Swift, see `Sources/LGTMNotifier`.
//!
//! What app and notifier send each other has to be the same in both languages. `tests/samples.rs` and `RustSampleTests.swift` hold on to that.

pub mod authorities;
pub mod channel;
pub mod config;
pub mod date;
pub mod gitea;
pub mod http;
pub mod json;
pub mod kept;
pub mod keys;
pub mod memory;
pub mod message;
pub mod notifier;
pub mod parallel;
pub mod problem;
pub mod proxy;
pub mod relay;
pub mod rules;
pub mod secret_files;
pub mod server;
pub mod settings;
pub mod setup_code;
pub mod slot;
pub mod state;
pub mod tls;

/// From `Version.swift`, see `build.rs`.
pub const VERSION: &str = env!("NOTIFIER_VERSION");
