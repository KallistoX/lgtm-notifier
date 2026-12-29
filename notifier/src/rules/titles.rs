//! What a notification says about a pull request.

use super::{answers::Check, pull::Pull, same};
use crate::message::Checks;
use unicode_segmentation::UnicodeSegmentation;

/// Renovate's table is right at the top of the text. The rest can be 200,000 characters long.
const REACH: usize = 5000;
const LONGEST: usize = 20_000;

/// If the pull request updates several things, naming one of them would be misleading.
pub fn title(pull: &Pull) -> String {
    match &bumps(pull.pr.body.as_deref().unwrap_or_default())[..] {
        [b] => format!("{} {} → {}", b.name(), b.from, b.to),
        _ => without_prefix(&pull.pr.title).to_owned(),
    }
}
/// How the checks are doing, if that fits the reason.
pub fn checks(pull: &Pull) -> Option<Checks> {
    if pull.is_ready() {
        return Some(match &pull.checks[..] {
            [] => Checks::None,
            all if all.iter().any(Check::is_green) => Checks::Green,
            _ => Checks::AllSkipped,
        });
    }
    if !pull.is_red() {
        return None;
    }
    Some(match &pull.red_checks().collect::<Vec<_>>()[..] {
        [one] => Checks::Failed(name(&one.context).to_owned()),
        all => Checks::SeveralFailed(all.len()),
    })
}

/// "build / config (pull_request)" -> "build / config"
fn name(context: &str) -> &str {
    let event = context.strip_suffix(')').and_then(|c| c.rsplit_once(" ("));
    match event {
        Some((name, e)) if !e.is_empty() && e.bytes().all(|b| b.is_ascii_lowercase() || b == b'_') => name,
        _ => context,
    }
}

/// Without what a conventional commit begins with: "chore(deps): update x" -> "update x"
fn without_prefix(title: &str) -> &str {
    let rest = title.trim_start_matches(|c: char| c.is_ascii_lowercase());
    let scoped = rest.strip_prefix('(').and_then(|r| r.split_once(')')).map_or(rest, |(_, r)| r);
    let after = scoped.strip_prefix('!').unwrap_or(scoped).strip_prefix(": ");
    match after {
        Some(a) if rest.len() < title.len() => a.trim_start_matches(' '),
        _ => title,
    }
}

/// One row of the table that Renovate puts into its pull requests.
struct Bump {
    package: String,
    from: String,
    to: String,
}
impl Bump {
    fn name(&self) -> &str {
        self.package.split('/').rfind(|p| !p.is_empty()).unwrap_or(&self.package)
    }
}

fn bumps(text: &str) -> Vec<Bump> {
    let mut result: Vec<Bump> = vec![];
    let Some(start) = text.find('|').filter(|&i| i < REACH) else { return result };
    let table = text[start..].grapheme_indices(true).nth(LONGEST).map_or(&text[start..], |(end, _)| &text[start..start + end]);
    let mut lines = table.split(['\n', '\r', '\u{b}', '\u{c}', '\u{85}', '\u{2028}', '\u{2029}']).filter(|l| !l.is_empty()).take_while(|l| l.starts_with('|'));
    let (Some(header), Some(separator)) = (lines.next(), lines.next()) else { return result };
    if !is_separator(separator) {
        return result;
    }
    let header = fields(header);
    let column = |name| header.iter().position(|h| h == name);
    let (Some(package), Some(change)) = (column("Package"), column("Change")) else { return result };
    for row in lines.map(fields) {
        let (Some(package), Some(change)) = (row.get(package), row.get(change)) else { continue };
        // Before splitting, because one link can be around both versions.
        let change = without_links(&change.replace('`', ""));
        let versions: Vec<String> = change.split('→').map(|v| v.trim_matches([' ', '=', '~', '>', '^']).to_owned()).collect();
        let [from, to] = &versions[..] else { continue };
        if from.is_empty() || to.is_empty() {
            continue;
        }
        let package = without_links(package).split(" (").next().unwrap_or_default().to_owned();
        let new = Bump { package, from: from.clone(), to: to.clone() };
        // The same package more than once: The more precise version counts.
        match result.iter_mut().find(|b| same(&b.package, &new.package)) {
            Some(old) if length(&new.from) > length(&old.from) => *old = new,
            Some(_) => {}
            None => result.push(new),
        }
    }
    result
}
/// In characters as a reader sees them.
fn length(s: &str) -> usize {
    s.graphemes(true).count()
}
fn is_separator(line: &str) -> bool {
    let t = trimmed(line);
    t.contains('-') && t.chars().all(|c| "|-: ".contains(c))
}

/// The cells of a row in a table.
fn fields(line: &str) -> Vec<String> {
    let (mut fields, mut escaped) = (vec![String::new()], false);
    for c in trimmed(line).chars() {
        let last = fields.last_mut().expect("never empty");
        match c {
            '|' if escaped => last.push('|'),
            _ if escaped => last.extend(['\\', c]),
            '|' => fields.push(String::new()),
            '\\' => {}
            _ => last.push(c),
        }
        escaped = c == '\\' && !escaped;
    }
    if escaped {
        fields.last_mut().expect("never empty").push('\\');
    }
    // Before the first line and after the last one there is nothing.
    if fields.last().is_some_and(|f| f.chars().all(char::is_whitespace)) {
        fields.pop();
    }
    fields.iter().skip(1).map(|f| trimmed(f).to_owned()).collect()
}

/// "[25.1.0](https://…)" -> "25.1.0"
fn without_links(s: &str) -> String {
    let (mut result, mut rest) = (String::new(), s);
    while let Some(start) = rest.find('[') {
        let link = rest[start + 1..].split_once(']').and_then(|(text, after)| Some((text, after.strip_prefix('(')?.split_once(')')?.1)));
        result += &rest[..start];
        rest = if let Some((text, after)) = link {
            result += text;
            after
        } else {
            result.push('[');
            &rest[start + 1..]
        };
    }
    result + rest
}

/// Without spaces around it, also those that are wider or not to be broken.
pub(super) fn trimmed(s: &str) -> &str {
    s.trim_matches(|c| matches!(c, '\t' | ' ' | '\u{a0}' | '\u{1680}' | '\u{2000}'..='\u{200b}' | '\u{202f}' | '\u{205f}' | '\u{3000}'))
}
