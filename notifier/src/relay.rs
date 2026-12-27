//! Passes encrypted notifications on to Apple. The interface is described in `docs/api.md` in push-relay.

use crate::{
    authorities::Authorities,
    http::{Answer, Client},
    json,
    keys::base64url,
    pairing::PairingKey,
    server::Server,
    setup_code::DeliveryAddress,
    slot::Slot,
};
use serde::{Deserialize, Serialize};
use std::time::Duration;
use ureq::http::Method;

/// What the relay refuses. The word in its answer counts, not the status.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RelayError {
    Unreachable,
    /// Something is wrong at the relay itself.
    Outage,
    AppleUnreachable,
    /// The iPhone signed off. The address stays valid.
    DeviceUnregistered,
    Blocked,
    UnknownAddress,
    /// The relay no longer sends anything for the app this iPhone has.
    UnknownApp,
    /// The mailbox is gone, or was never there.
    UnknownPairing,
    /// Something is in the mailbox already.
    PairingUsed,
    RateLimited {
        after: Option<i64>,
    },
    TooLarge,
    Unreadable,
}

impl RelayError {
    fn new(a: &Answer) -> Self {
        #[derive(Deserialize)]
        struct Refusal {
            error: String,
        }
        match serde_json::from_slice::<Refusal>(&a.body).map(|r| r.error).as_deref() {
            Ok("device_unregistered") => Self::DeviceUnregistered,
            Ok("address_blocked" | "device_blocked") => Self::Blocked,
            Ok("unknown_address") => Self::UnknownAddress,
            Ok("unknown_app") => Self::UnknownApp,
            Ok("too_large") => Self::TooLarge,
            Ok("unknown_pairing") => Self::UnknownPairing,
            Ok("pairing_used") => Self::PairingUsed,
            Ok("rate_limited") => Self::RateLimited { after: a.header("Retry-After").and_then(|h| h.parse().ok()) },
            Ok("internal") => Self::Outage,
            Ok("apns_unavailable") => Self::AppleUnreachable,
            _ if a.status >= 500 => Self::Outage,
            _ => Self::Unreadable,
        }
    }
    /// How many seconds to leave the relay alone after so many failures in a row. `None`: no need for it.
    pub fn pause(self, failures: u32) -> Option<i64> {
        match self {
            Self::RateLimited { after } => Some(after.unwrap_or(60).clamp(1, 3600)),
            Self::Unreachable | Self::Outage => Some((30 << failures.min(5)).min(900)),
            _ => None,
        }
    }
}

#[derive(Debug, PartialEq, Eq)]
pub enum Stored {
    Nothing,
    Unchanged,
    /// `tag`: to ask next time whether this is still the latest.
    Found {
        sealed: Vec<u8>,
        tag: Option<String>,
    },
}

pub struct Relay {
    client: Client,
    /// The whole header. The address is only there, because the ones in a URL end up in access logs.
    authorization: String,
}

impl Relay {
    pub fn new(server: &Server, address: &DeliveryAddress, authorities: &Authorities, environment: impl Fn(&str) -> Option<String>) -> Result<Self, RelayError> {
        Self::with(server, &address.text(), authorities, environment)
    }
    fn with(server: &Server, credential: &str, authorities: &Authorities, environment: impl Fn(&str) -> Option<String>) -> Result<Self, RelayError> {
        let client = Client::new(&server.base, authorities, environment).map_err(|_| RelayError::Unreachable)?;
        Ok(Self { client, authorization: format!("Bearer {credential}") })
    }

    /// `lifetime`: how many seconds Apple keeps trying if the device cannot be reached. A later notification with the same `collapse_id` replaces this one.
    pub fn send(&self, sealed: &[u8], lifetime: i64, collapse_id: &str) -> Result<(), RelayError> {
        #[derive(Serialize)]
        struct Notification<'a> {
            payload: String,
            ttl: i64,
            collapse_id: &'a str,
        }
        let body = json::sorted(&Notification { payload: base64url(sealed), ttl: lifetime, collapse_id });
        self.ask(Method::POST, "/v1/notification", &[("Content-Type", "application/json")], Some(&body), &[201]).map(drop)
    }
    pub fn settings(&self, tag: Option<&str>) -> Result<Stored, RelayError> {
        let tag: Vec<_> = tag.map(|t| ("If-None-Match", t)).into_iter().collect();
        let a = self.ask(Method::GET, &format!("/v1/slots/{}", Slot::Settings.name()), &tag, None, &[200, 204, 304])?;
        Ok(match a.status {
            204 => Stored::Nothing,
            304 => Stored::Unchanged,
            _ => Stored::Found { tag: a.header("ETag").map(str::to_owned), sealed: a.body },
        })
    }
    pub fn put_state(&self, sealed: &[u8]) -> Result<(), RelayError> {
        self.ask(Method::PUT, &format!("/v1/slots/{}", Slot::State.name()), &[("Content-Type", "application/octet-stream")], Some(sealed), &[204]).map(drop)
    }

    fn ask(&self, method: Method, path: &str, headers: &[(&str, &str)], body: Option<&[u8]>, expected: &[u16]) -> Result<Answer, RelayError> {
        let headers = [&[("Authorization", self.authorization.as_str())], headers].concat();
        let a = self.client.send(method, path, &headers, body).map_err(|_| RelayError::Unreachable)?;
        if expected.contains(&a.status) { Ok(a) } else { Err(RelayError::new(&a)) }
    }
}

/// Holds the sealed setup code from the app until the notifier fetches it. Exists for ten minutes at most.
pub struct Mailbox(Relay);

impl Mailbox {
    const PATH: &str = "/v1/pairing";
    const LONGEST: i64 = 3600;

    pub fn new(server: &Server, key: &PairingKey, authorities: &Authorities, environment: impl Fn(&str) -> Option<String>) -> Result<Self, RelayError> {
        Relay::with(server, &key.mailbox(), authorities, environment).map(Self)
    }
    /// Returns how long it will be there. Changes nothing if it is there already.
    pub fn open(&self) -> Result<Duration, RelayError> {
        #[derive(Deserialize)]
        struct Opened {
            expires_in: i64,
        }
        // Without any body, `ureq` would announce one of unknown length.
        let a = self.0.ask(Method::POST, Self::PATH, &[], Some(b""), &[201])?;
        let o: Opened = serde_json::from_slice(&a.body).map_err(|_| RelayError::Unreadable)?;
        Ok(Duration::from_secs(o.expires_in.clamp(0, Self::LONGEST) as u64))
    }
    /// `None`: nobody has used it yet.
    pub fn fetch(&self) -> Result<Option<Vec<u8>>, RelayError> {
        let a = self.0.ask(Method::GET, Self::PATH, &[], None, &[200, 204])?;
        Ok((a.status == 200).then_some(a.body))
    }
    /// `PairingUsed`: too late.
    pub fn cancel(&self) -> Result<(), RelayError> {
        self.0.ask(Method::DELETE, Self::PATH, &[], None, &[204]).map(drop)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use ureq::http::HeaderMap;

    #[test]
    fn the_word_counts() {
        let wait = |n: &str| HeaderMap::from_iter([("retry-after".parse().unwrap(), n.parse().unwrap())]);
        for (status, body, expected) in [
            (410, r#"{"error":"unknown_address"}"#, RelayError::UnknownAddress),
            (409, r#"{"error":"device_unregistered"}"#, RelayError::DeviceUnregistered),
            (409, r#"{"error":"device_blocked"}"#, RelayError::Blocked),
            (409, r#"{"error":"address_blocked"}"#, RelayError::Blocked),
            (410, r#"{"error":"unknown_pairing"}"#, RelayError::UnknownPairing),
            (409, r#"{"error":"pairing_used"}"#, RelayError::PairingUsed),
            (413, r#"{"error":"too_large"}"#, RelayError::TooLarge),
            (429, r#"{"error":"rate_limited"}"#, RelayError::RateLimited { after: Some(7) }),
            (500, r#"{"error":"internal"}"#, RelayError::Outage),
            (503, r#"{"error":"apns_unavailable"}"#, RelayError::AppleUnreachable),
            // There is something in front of the relay that sends its own pages.
            (502, "<html>", RelayError::Outage),
            (404, "<html>", RelayError::Unreadable),
            (400, r#"{"error":"something new"}"#, RelayError::Unreadable),
        ] {
            assert_eq!(RelayError::new(&Answer { status, headers: wait("7"), body: body.into() }), expected);
        }
    }

    #[test]
    fn how_long_to_pause() {
        assert_eq!([0, 1, 4, 5, 99].map(|n| RelayError::Unreachable.pause(n)), [30, 60, 480, 900, 900].map(Some));
        assert_eq!([None, Some(0), Some(90), Some(86_400)].map(|after| RelayError::RateLimited { after }.pause(3)), [60, 1, 90, 3600].map(Some));
        assert_eq!(RelayError::AppleUnreachable.pause(3), None);
    }
}
