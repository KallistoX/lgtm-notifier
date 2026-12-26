//! What decides: when a pull request is ready, and when there is a notification. The same as `Sources/LGTMCore/Rules/` in Swift, where the app has it from.
//!
//! Both have to pass every case in `cases/`, and every place in here has to be reached by one. No network, no clock and no files in here.

pub mod answers;
pub mod glob;
pub mod loading;
pub mod notifying;
pub mod protection;
pub mod pull;
pub mod titles;

use unicode_normalization::{UnicodeNormalization, is_nfc};

/// For Swift the two ways to write "é" are the same.
fn normal(s: &str) -> String {
    if is_nfc(s) { s.to_owned() } else { s.nfc().collect() }
}
fn same(a: &str, b: &str) -> bool {
    a == b || normal(a) == normal(b)
}
/// Letter by letter, so without the special "ς" at the end of a word that Rust knows and Swift does not.
fn lowercase(s: &str) -> String {
    s.chars().flat_map(char::to_lowercase).collect()
}
/// Regardless of upper and lower case. By way of the capital letters, because then "ß" and "SS" are the same, like for Swift.
fn same_letters(a: &str, b: &str) -> bool {
    let fold = |s: &str| lowercase(&normal(s).to_lowercase().to_uppercase()).nfc().collect::<String>();
    fold(a) == fold(b)
}
