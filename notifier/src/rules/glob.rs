//! Patterns the way Gitea compares them (`modules/glob/glob.go`, 28.5.0): `*` and `?` stop at the separators, `**` does not.
//!
//! Written out instead of handing it to regular expressions, because those differ between Swift, Rust and Go. Every step works on single code points,
//! like Gitea: for it the two ways to write "é" are different.

use std::{collections::BTreeSet, iter::Peekable, ops::RangeInclusive, str::Chars};

#[derive(Clone)]
enum Characters {
    Only(char),
    AnyButNewline,
    NoneOf(Vec<char>),
    OneOf(Vec<RangeInclusive<char>>),
    AllBut(Vec<RangeInclusive<char>>),
}
impl Characters {
    fn contains(&self, c: char) -> bool {
        match self {
            Self::Only(o) => c == *o,
            Self::AnyButNewline => c != '\n',
            Self::NoneOf(s) => !s.contains(&c),
            Self::OneOf(ranges) => ranges.iter().any(|r| r.contains(&c)),
            Self::AllBut(ranges) => !ranges.iter().any(|r| r.contains(&c)),
        }
    }
}
enum Part {
    One(Characters),
    Many(Characters),
    Either(Vec<Vec<Part>>),
}
pub struct Glob(Vec<Part>);

pub fn is_pattern(s: &str) -> bool {
    s.contains(['*', '?', '\\', '[', ']', '{', '}'])
}
pub fn matches(text: &str, pattern: &str, separators: &str) -> bool {
    Glob::new(pattern, separators).is_some_and(|g| g.matches(text))
}

impl Glob {
    /// `None` if the pattern is empty or incomplete. The same for some that Gitea would accept but nobody writes: `[]a]` and `[[:alpha:]]`.
    pub fn new(pattern: &str, separators: &str) -> Option<Self> {
        let one = if separators.is_empty() { Characters::AnyButNewline } else { Characters::NoneOf(separators.chars().collect()) };
        let mut rest = pattern.chars().peekable();
        rest.peek()?;
        Some(Self(vec![Part::Either(read(&mut rest, false, &one)?)]))
    }

    pub fn matches(&self, text: &str) -> bool {
        let text: Vec<char> = text.chars().collect();
        ends(&self.0, &text, BTreeSet::from([0])).contains(&text.len())
    }
}

/// The alternatives up to the closing brace, outside of braces only one.
fn read(rest: &mut Peekable<Chars>, in_braces: bool, one: &Characters) -> Option<Vec<Vec<Part>>> {
    let (mut all, mut current) = (vec![], vec![]);
    while let Some(c) = rest.next() {
        current.push(match c {
            '}' if in_braces => {
                all.push(current);
                return Some(all);
            }
            ',' if in_braces => {
                all.push(std::mem::take(&mut current));
                continue;
            }
            '*' if rest.next_if_eq(&'*').is_some() => Part::Many(Characters::AnyButNewline),
            '*' => Part::Many(one.clone()),
            '?' => Part::One(one.clone()),
            '[' => Part::One(read_set(rest)?),
            '{' => Part::Either(read(rest, true, one)?),
            '\\' => Part::One(Characters::Only(rest.next()?)),
            _ => Part::One(Characters::Only(c)),
        });
    }
    if in_braces { None } else { Some(vec![current]) }
}
/// `[a-z_]` or `[!a-z_]`, after the opening bracket.
fn read_set(rest: &mut Peekable<Chars>) -> Option<Characters> {
    let except = rest.next_if_eq(&'!').is_some();
    // Whether it is written with a backslash, too.
    let mut found = vec![];
    loop {
        match rest.next()? {
            ']' => break,
            '\\' => found.push((rest.next()?, true)),
            c => found.push((c, false)),
        }
    }
    let ranges = ranges(&found)?;
    Some(if except { Characters::AllBut(ranges) } else { Characters::OneOf(ranges) })
}
fn ranges(found: &[(char, bool)]) -> Option<Vec<RangeInclusive<char>>> {
    let sign = |i: usize, c: char| found.get(i) == Some(&(c, false));
    let (mut result, mut i) = (vec![], 0);
    while i < found.len() {
        // The beginning of a named set.
        if sign(i, '[') && sign(i + 1, ':') {
            return None;
        }
        let first = found[i].0;
        let is_range = sign(i + 1, '-') && i + 2 < found.len();
        let last = if is_range { found[i + 2].0 } else { first };
        if first > last {
            return None;
        }
        result.push(first..=last);
        i += if is_range { 3 } else { 1 };
    }
    if result.is_empty() { None } else { Some(result) }
}

/// Every place in the text where the parts can end. That way a pattern with many `*` does not take forever.
fn ends(parts: &[Part], text: &[char], starts: BTreeSet<usize>) -> BTreeSet<usize> {
    parts.iter().fold(starts, |places, part| match part {
        Part::One(c) => places.into_iter().filter(|&i| text.get(i).is_some_and(|&t| c.contains(t))).map(|i| i + 1).collect(),
        Part::Many(c) => {
            let mut result = places.clone();
            for mut i in places {
                while text.get(i).is_some_and(|&t| c.contains(t)) && result.insert(i + 1) {
                    i += 1;
                }
            }
            result
        }
        Part::Either(all) => all.iter().flat_map(|p| ends(p, text, places.clone())).collect(),
    })
}
