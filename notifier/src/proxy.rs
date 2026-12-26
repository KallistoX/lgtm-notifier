//! Which proxy to use, by the same rules as the Swift notifier and `curl`. `ureq` has rules of its own, where `ALL_PROXY` wins over `HTTPS_PROXY`.

use std::net::IpAddr;

/// For an https connection to `host`. `GITEA_INTERNAL_URL` with http never needs one: it is there to reach Gitea directly.
///
/// The small spelling wins, and an empty value counts as none, because Compose passes one on if someone leaves it out there.
pub fn for_host(host: &str, environment: impl Fn(&str) -> Option<String>) -> Option<String> {
    let first = |names: [&str; 2]| names.iter().find_map(|n| environment(n).map(|v| v.trim().to_owned()).filter(|v| !v.is_empty()));
    let proxy = first(["https_proxy", "HTTPS_PROXY"]).or_else(|| first(["all_proxy", "ALL_PROXY"]))?;
    let excluded = first(["no_proxy", "NO_PROXY"]).is_some_and(|list| excludes(&list, host));
    (!excluded).then_some(proxy)
}

/// Names with everything below them, addresses and ranges of addresses, separated by commas or spaces. A single `*` means every host.
fn excludes(list: &str, host: &str) -> bool {
    if list == "*" {
        return true;
    }
    let host = host.trim_start_matches('[').trim_end_matches([']', '.']).to_ascii_lowercase();
    let address: Option<IpAddr> = host.parse().ok();
    list.split([',', ' ']).filter(|e| !e.is_empty()).any(|entry| match address {
        Some(a) => {
            let (range, bits) = entry.split_once('/').map_or((entry, None), |(r, b)| (r, Some(b)));
            let Ok(range) = range.trim_matches(['[', ']']).parse::<IpAddr>() else { return false };
            bits.map_or(a == range, |b| b.parse().is_ok_and(|b| same_start(a, range, b)))
        }
        None => {
            let name = entry.trim_start_matches('.').trim_end_matches('.').to_ascii_lowercase();
            !name.is_empty() && host.strip_suffix(&name).is_some_and(|rest| rest.is_empty() || rest.ends_with('.'))
        }
    })
}

fn same_start(a: IpAddr, b: IpAddr, bits: u32) -> bool {
    match (a, b) {
        (IpAddr::V4(a), IpAddr::V4(b)) if bits <= 32 => (a.to_bits() ^ b.to_bits()).leading_zeros() >= bits,
        (IpAddr::V6(a), IpAddr::V6(b)) if bits <= 128 => (a.to_bits() ^ b.to_bits()).leading_zeros() >= bits,
        _ => false,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn chosen(host: &str, set: &[(&str, &str)]) -> Option<String> {
        for_host(host, |n| set.iter().find(|(k, _)| *k == n).map(|(_, v)| v.to_string()))
    }

    /// Tried with the Swift notifier 1.0.1 on 2026-12-26.
    #[test]
    fn which_one_wins() {
        for (set, expected) in [
            (&[][..], None),
            (&[("HTTPS_PROXY", "a")], Some("a")),
            (&[("https_proxy", "a"), ("HTTPS_PROXY", "b")], Some("a")),
            (&[("ALL_PROXY", "a")], Some("a")),
            (&[("all_proxy", "a")], Some("a")),
            (&[("ALL_PROXY", "a"), ("HTTPS_PROXY", "b")], Some("b")),
            (&[("HTTPS_PROXY", ""), ("ALL_PROXY", "a")], Some("a")),
            (&[("HTTP_PROXY", "a"), ("http_proxy", "a")], None),
            (&[("HTTPS_PROXY", "a"), ("NO_PROXY", "push.test")], None),
            (&[("HTTPS_PROXY", "a"), ("NO_PROXY", "foo,.test")], None),
            (&[("HTTPS_PROXY", "a"), ("no_proxy", "*")], None),
            (&[("HTTPS_PROXY", "a"), ("no_proxy", "other"), ("NO_PROXY", "*")], Some("a")),
        ] {
            assert_eq!(chosen("push.test", set).as_deref(), expected, "{set:?}");
        }
    }

    #[test]
    fn exceptions() {
        for (list, host, expected) in [
            ("git.example", "GIT.example", true),
            ("example", "git.example", true),
            ("it.example", "git.example", false),
            ("git.example.", "git.example", true),
            ("a b,  git.example", "git.example", true),
            ("*.example", "git.example", false),
            (",.,", "git.example", false),
            ("198.51.100.0/24", "198.51.100.3", true),
            ("198.51.100.0/24", "198.51.101.3", false),
            ("198.51.100.3", "198.51.100.3", true),
            ("51.100.3", "198.51.100.3", false),
            ("198.51.100.0/33,198.51.100.0/x", "198.51.100.0", false),
            ("0.0.0.0/0", "198.51.100.3", true),
            ("fd00::/8", "[fd12::1]", true),
            ("[fd12::1]", "[fd12::1]", true),
            ("fd00::/8", "198.51.100.3", false),
            ("198.51.100.0/24", "198.example", false),
        ] {
            assert_eq!(excludes(list, host), expected, "{list} {host}");
        }
    }
}
