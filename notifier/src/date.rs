use serde::{Deserialize, Serialize};
use std::{
    ops::{Add, Sub},
    time::{Duration, SystemTime, UNIX_EPOCH},
};

/// Seconds since 2001, with fractions. That is how Swift counts, and how the times are in `state.json`. Counting the same way, nothing gets rounded when
/// the two notifiers take turns with the same file.
#[derive(Clone, Copy, Debug, PartialEq, PartialOrd, Serialize, Deserialize)]
#[serde(transparent)]
pub struct Date(pub f64);

impl Add<f64> for Date {
    type Output = Self;
    fn add(self, seconds: f64) -> Self {
        Self(self.0 + seconds)
    }
}
impl Sub for Date {
    type Output = f64;
    fn sub(self, earlier: Self) -> f64 {
        self.0 - earlier.0
    }
}

/// From 1970 to 2001.
const OFFSET: f64 = 978_307_200.0;

impl Date {
    pub fn now() -> Self {
        Self::from_unix(SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or(Duration::ZERO).as_secs_f64())
    }
    pub fn min(self, other: Self) -> Self {
        Self(self.0.min(other.0))
    }
    pub fn max(self, other: Self) -> Self {
        Self(self.0.max(other.0))
    }
    pub fn from_unix(seconds: f64) -> Self {
        Self(seconds - OFFSET)
    }
    /// "2026-12-20T10:00:00Z" or with "+01:00", like Gitea writes it. Swift accepts more than that.
    pub fn read(s: &str) -> Option<Self> {
        let (day, time) = s.split_once('T')?;
        let (clock, offset) = time.split_at_checked(8)?;
        let numbers = |s: &str, sign, lengths: &[usize]| {
            let parts: Vec<&str> = s.split(sign).collect();
            let fits = parts.len() == lengths.len() && parts.iter().zip(lengths).all(|(p, &n)| p.len() == n && p.bytes().all(|b| b.is_ascii_digit()));
            fits.then(|| parts.iter().map(|p| p.parse().expect("only digits")).collect::<Vec<i64>>())
        };
        let (d, c) = (numbers(day, '-', &[4, 2, 2])?, numbers(clock, ':', &[2, 2, 2])?);
        let (rest, sign) = offset.strip_prefix('+').map(|o| (o, 1)).or_else(|| offset.strip_prefix('-').map(|o| (o, -1))).unwrap_or(("00:00", 0));
        let o = numbers(rest, ':', &[2, 2])?;
        if sign == 0 && offset != "Z" || !(1..=12).contains(&d[1]) || !(1..=31).contains(&d[2]) || c[0] > 23 || c[1] > 59 || c[2] > 59 {
            return None;
        }
        // Counted from March, the odd month is at the end. A year of 365 days, and in 400 of them 97 more.
        let (year, month) = if d[1] > 2 { (d[0], d[1] - 3) } else { (d[0] - 1, d[1] + 9) };
        let days = 365 * year + year.div_euclid(4) - year.div_euclid(100) + year.div_euclid(400) + (153 * month + 2) / 5 + d[2] - 719_469;
        Some(Self::from_unix((days * 86_400 + c[0] * 3600 + c[1] * 60 + c[2] - sign * (o[0] * 3600 + o[1] * 60)) as f64))
    }
    /// "Wed, 23 Dec 2026 12:01:30 GMT", the way HTTP writes a point in time.
    pub fn read_http(s: &str) -> Option<Self> {
        let [_, day, month, year, clock, "GMT"] = s.split(' ').collect::<Vec<_>>()[..] else { return None };
        let month = 1 + ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"].iter().position(|m| *m == month)?;
        Self::read(&format!("{year}-{month:02}-{day}T{clock}Z"))
    }
    /// "2026-12-20T10:00:00Z", without the fractions.
    pub fn text(self) -> String {
        let (day, second) = (self.unix().div_euclid(86_400), self.unix().rem_euclid(86_400));
        // Counted from March again, see above.
        let n = day + 719_468;
        let (era, n) = (n.div_euclid(146_097), n.rem_euclid(146_097));
        let year = (n - n / 1460 + n / 36_524 - n / 146_096) / 365;
        let n = n - (365 * year + year / 4 - year / 100);
        let m = (5 * n + 2) / 153;
        let (day, month) = (n - (153 * m + 2) / 5 + 1, if m < 10 { m + 3 } else { m - 9 });
        let year = 400 * era + year + i64::from(month < 3);
        format!("{year:04}-{month:02}-{day:02}T{:02}:{:02}:{:02}Z", second / 3600, second / 60 % 60, second % 60)
    }
    /// Whole seconds since 1970, for everything that is sent.
    pub fn unix(self) -> i64 {
        (self.0 + OFFSET) as i64
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The numbers are Swift's, but not before 1582: there, Swift goes by the Julian calendar. Gitea has such a time only for "never", and it just has to be long ago.
    #[test]
    fn reads_times() {
        for (text, time) in [
            ("2026-12-20T10:00:00Z", 819_453_600.0),
            ("2026-12-20T10:00:00+01:00", 819_450_000.0),
            ("2026-12-20T10:00:00-00:30", 819_455_400.0),
            ("0001-01-01T00:00:00Z", -63_113_904_000.0),
            ("9999-12-31T23:59:59Z", 252_423_993_599.0),
            ("1500-03-01T00:00:00Z", -15_804_979_200.0),
        ] {
            assert_eq!(Date::read(text), Some(Date(time)), "{text}");
        }
        for text in [
            "",
            "yesterday",
            "2026-12-20",
            "2026-12-20T10:00:00",
            "2026-13-01T00:00:00Z",
            "2026-01-00T00:00:00Z",
            "2026-12-20T10:00:00+24",
            "2026-12-20Tä0:00:00Z",
            "2026-12-20T1a:00:00Z",
        ] {
            assert_eq!(Date::read(text), None, "{text}");
        }
    }

    #[test]
    fn writes_times() {
        for text in
            ["2026-12-20T10:00:00Z", "2024-02-29T23:59:59Z", "2000-02-29T00:00:00Z", "2100-02-28T12:00:01Z", "2100-03-01T00:00:00Z", "2027-01-01T00:00:00Z", "1970-01-01T00:00:00Z"]
        {
            assert_eq!(Date::read(text).unwrap().text(), text);
        }
        for day in 0..60_000_i64 {
            let d = Date::from_unix((day * 86_400) as f64);
            assert_eq!(Date::read(&d.text()), Some(d));
        }
    }

    #[test]
    fn reads_times_from_http() {
        assert_eq!(Date::read_http("Wed, 23 Dec 2026 12:01:30 GMT"), Date::read("2026-12-23T12:01:30Z"));
        for text in ["", "90", "Wed, 23 Dez 2026 12:01:30 GMT", "Wed, 23 Dec 2026 12:01:30 CET", "Wed, 23 Dec 26 12:01:30 GMT", "Wed, 23 Dec 2026 GMT"] {
            assert_eq!(Date::read_http(text), None, "{text}");
        }
    }

    #[test]
    fn counts_like_swift() {
        assert_eq!(Date::from_unix(1_798_000_000.0), Date(819_692_800.0));
        assert_eq!(Date(819_692_800.75).unix(), 1_798_000_000);
        assert!(Date::now().unix() > 1_798_000_000 - 86_400 * 365);
    }
}
