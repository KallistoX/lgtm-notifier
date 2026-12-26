//! What matters about the network, against servers in this process.

use flate2::{Compression, write::GzEncoder};
use lgtm_notifier::{
    authorities::Authorities,
    http::{Client, Failure, LIMIT},
};
use std::{
    io::{Read, Write},
    net::{Shutdown, TcpListener, TcpStream},
    sync::{Arc, Mutex},
    thread,
    time::Duration,
};
use ureq::http::Method;

#[path = "common/net.rs"]
mod net;
use net::*;

fn ok(_: &str, s: &mut dyn Stream) -> bool {
    s.write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok").is_ok()
}
fn plain(s: &Server) -> Client {
    Client::new(&format!("http://localhost:{}", s.port), &Authorities::usual(), |_| None).unwrap()
}
fn asked(name: &str, s: &Server, a: &Authorities) -> Result<Vec<u8>, Failure> {
    Client::new(&format!("https://{name}:{}", s.port), a, |_| None).unwrap().get("/", &[]).map(|a| a.body)
}

// MARK: Tests

/// Which certificates of people's own servers work. The Swift notifier 1.0.1 differs only in the last line, there it accepts the name.
#[test]
fn own_certificates() {
    let ca = authority();
    let works = Ok(b"ok".to_vec());
    let signed = certificate("localhost", true, Some(false), VALID, Some(&ca));
    assert_eq!(asked("localhost", &server(Some(&signed), ok), &trusting(&ca)), works, "own authority");
    // The one `openssl req -x509` makes says that it is an authority. rustls refuses it.
    for says in [Some(true), Some(false), None] {
        let own = certificate("localhost", true, says, VALID, None);
        assert_eq!(asked("localhost", &server(Some(&own), ok), &trusting(&own)), works, "self-signed {says:?}");
    }
    // Only a part of the way up is in the file.
    let (server_with_more, between) = with_one_between(&ca);
    for (known, name) in [(&ca, "the one at the top"), (&between, "the one in between"), (&server_with_more, "the server itself")] {
        assert_eq!(asked("localhost", &server(Some(&server_with_more), ok), &trusting(known)), works, "{name}");
    }
    let old = certificate("localhost", false, Some(false), VALID, Some(&ca));
    assert_eq!(asked("localhost", &server(Some(&old), ok), &trusting(&ca)), Err(Failure::WrongName), "name only in CN");
}

#[test]
fn certificates_nobody_should_believe() {
    let ca = authority();
    let refused = |c: &Certificate, a: &Authorities, expected| {
        let s = server(Some(c), ok);
        assert_eq!(asked("localhost", &s, a), Err(expected));
        // Not even the request with the token got there.
        assert!(s.seen().is_empty());
    };
    let signed = certificate("localhost", true, Some(false), VALID, Some(&ca));
    refused(&signed, &Authorities::usual(), Failure::Certificate);
    refused(&signed, &trusting(&authority()), Failure::Certificate);
    let (another, _) = with_one_between(&ca);
    refused(&signed, &trusting(&another), Failure::Certificate);
    let (deep, between) = with_one_between(&ca);
    refused(&deep, &trusting(&signed), Failure::Certificate);
    refused(&signed, &trusting(&between), Failure::Certificate);
    refused(&certificate("localhost", true, Some(false), (-9, -2), Some(&ca)), &trusting(&ca), Failure::Certificate);
    refused(&certificate("localhost", true, Some(false), (2, 9), Some(&ca)), &trusting(&ca), Failure::Certificate);
    refused(&certificate("git.example", true, Some(false), VALID, Some(&ca)), &trusting(&ca), Failure::WrongName);
    let expired = certificate("localhost", true, Some(true), (-9, -2), None);
    refused(&expired, &trusting(&expired), Failure::Certificate);
    // Signed by a certificate that may not sign.
    let server_only = certificate("Not an authority", false, Some(false), VALID, None);
    refused(&certificate("localhost", true, Some(false), VALID, Some(&server_only)), &trusting(&server_only), Failure::Certificate);
}

#[test]
fn what_it_sends() {
    let s = server(None, ok);
    let c = plain(&s);
    c.get("/v1/slots/settings", &[("Authorization", "Bearer x"), ("If-None-Match", "\"7\"")]).unwrap();
    c.send(Method::POST, "/v1/notification", &[("Content-Type", "application/json")], Some(b"{}")).unwrap();
    let sorted = |r: &str| {
        let mut l: Vec<String> = r.split("\r\n").map(str::to_lowercase).filter(|l| !l.is_empty()).collect();
        l[1..].sort();
        l
    };
    let (host, agent) = (format!("host: localhost:{}", s.port), format!("user-agent: lgtm-notifier/{}", lgtm_notifier::VERSION));
    let seen = s.seen();
    assert_eq!(
        sorted(&seen[0]),
        ["get /v1/slots/settings http/1.1", "accept-encoding: gzip", "accept-language: en", "accept: */*", "authorization: bearer x", &host, "if-none-match: \"7\"", &agent]
    );
    assert_eq!(
        sorted(&seen[1]),
        [
            "post /v1/notification http/1.1",
            "accept-encoding: gzip",
            "accept-language: en",
            "accept: */*",
            "content-length: 2",
            "content-type: application/json",
            &host,
            &agent,
            "{}"
        ]
    );
}

/// Whatever stands there would get the token.
#[test]
fn follows_no_redirect() {
    let other = server(None, ok);
    let to = format!("http://localhost:{}/", other.port);
    for code in [301, 302, 303, 307, 308] {
        let to = to.clone();
        let s = server(None, move |_, s| s.write_all(format!("HTTP/1.1 {code} Moved\r\nLocation: {to}\r\nContent-Length: 0\r\n\r\n").as_bytes()).is_ok());
        assert_eq!(plain(&s).get("/", &[("Authorization", "token x")]).unwrap().status, code);
        assert_eq!(s.seen().len(), 1);
    }
    assert!(other.seen().is_empty());
}

#[test]
fn answers_without_a_body_and_with_an_error() {
    let s = server(None, |r, s| {
        let a = match r.split(' ').nth(1).unwrap() {
            "/none" => "HTTP/1.1 204 No Content\r\n\r\n",
            "/same" => "HTTP/1.1 304 Not Modified\r\nETag: \"7\"\r\n\r\n",
            _ => "HTTP/1.1 429 Slow\r\nRetry-After: 30\r\nContent-Length: 4\r\n\r\nlate",
        };
        s.write_all(a.as_bytes()).is_ok()
    });
    let c = plain(&s);
    let a = c.get("/none", &[]).unwrap();
    assert!(a.status == 204 && a.body.is_empty());
    let a = c.get("/same", &[]).unwrap();
    assert!(a.status == 304 && a.headers["etag"] == "\"7\"");
    let a = c.get("/slow", &[]).unwrap();
    assert!(a.status == 429 && a.headers["retry-after"] == "30" && a.body == b"late");
}

fn packed(d: &[u8]) -> Vec<u8> {
    let mut e = GzEncoder::new(Vec::new(), Compression::best());
    e.write_all(d).unwrap();
    e.finish().unwrap()
}
#[test]
fn compressed() {
    let s = server(None, |r, s| {
        // The second one is small on the way and large afterwards.
        let d = packed(&if r.starts_with("GET /small") { b"hello".to_vec() } else { vec![b' '; LIMIT + 1] });
        assert!(d.len() < 100_000);
        s.write_all(format!("HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nContent-Length: {}\r\n\r\n", d.len()).as_bytes()).is_ok() && s.write_all(&d).is_ok()
    });
    assert_eq!(plain(&s).get("/small", &[]).unwrap().body, b"hello");
    assert_eq!(plain(&s).get("/large", &[]).err(), Some(Failure::TooLarge));
}

#[test]
fn too_large_stops_while_loading() {
    let sent = Arc::new(Mutex::new(0));
    let count = sent.clone();
    let s = server(None, move |r, s| {
        if r.starts_with("GET /exact") {
            return s.write_all(format!("HTTP/1.1 200 OK\r\nContent-Length: {LIMIT}\r\n\r\n").as_bytes()).is_ok() && s.write_all(&vec![b' '; LIMIT]).is_ok();
        }
        // Never ends on its own.
        s.write_all(b"HTTP/1.1 200 OK\r\n\r\n").unwrap();
        while s.write_all(&[b' '; 65_536]).is_ok() {
            *count.lock().unwrap() += 65_536;
        }
        false
    });
    assert_eq!(plain(&s).get("/exact", &[]).unwrap().body.len(), LIMIT);
    assert_eq!(plain(&s).get("/", &[]).err(), Some(Failure::TooLarge));
    thread::sleep(Duration::from_millis(200));
    // The rest is what the system keeps in between.
    let sent = *sent.lock().unwrap();
    assert!(sent > LIMIT / 2 && sent < 3 * LIMIT, "{sent}");
}

/// A server may close a connection that is not used right now, without saying so.
#[test]
fn a_closed_connection_is_replaced() {
    let s = server(None, |r, s| ok(r, s) && false);
    let c = plain(&s);
    for _ in 0..3 {
        assert_eq!(c.get("/", &[]).unwrap().body, b"ok");
        thread::sleep(Duration::from_millis(50));
    }
    assert_eq!(s.seen().len(), 3);
}

#[test]
fn an_answer_that_breaks_off_is_none() {
    let s = server(None, |_, s| s.write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 9\r\n\r\nok").is_ok() && false);
    assert!(matches!(plain(&s).get("/", &[]).err(), Some(Failure::Unreachable(_))));
}

#[test]
fn nobody_there() {
    let port = TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap().port();
    let c = |base: &str| Client::new(base, &Authorities::usual(), |_| None).unwrap().get("/", &[]).err();
    assert_eq!(c(&format!("http://127.0.0.1:{port}")), Some(Failure::Unreachable("connection refused")));
    assert_eq!(c("http://missing.invalid"), Some(Failure::Unreachable("unknown host")));
}

/// A line break in the token would otherwise add a header of its own.
#[test]
fn nothing_slips_into_the_request() {
    let s = server(None, ok);
    let bad = Some(Failure::Unreachable("not a valid request"));
    assert_eq!(plain(&s).get("/", &[("Authorization", "token a\r\nX: y")]).err(), bad);
    assert_eq!(plain(&s).get("/a b\r\nX: y", &[]).err(), bad);
    assert!(s.seen().is_empty());
}

fn both_ways(a: TcpStream, b: TcpStream) {
    let copy = |mut from: TcpStream, mut to: TcpStream| {
        thread::spawn(move || {
            let _ = std::io::copy(&mut from, &mut to);
            let _ = to.shutdown(Shutdown::Write);
        })
    };
    let back = copy(b.try_clone().unwrap(), a.try_clone().unwrap());
    let _ = copy(a, b).join();
    let _ = back.join();
}

/// Only the proxies here know where "git.example" is. So the answer proves that they were used, and that they look up the name.
#[test]
fn through_a_proxy() {
    let ca = authority();
    let s = server(Some(&certificate("git.example", true, Some(false), VALID, Some(&ca))), ok);
    let (target, seen) = (s.port, Seen::default());
    let log = seen.clone();
    let http = listen(move |mut c| {
        let r = request(&mut c).unwrap();
        log.lock().unwrap().push(r.lines().next().unwrap().to_owned());
        c.write_all(b"HTTP/1.1 200 OK\r\n\r\n").unwrap();
        both_ways(c, TcpStream::connect(("127.0.0.1", target)).unwrap());
    });
    let socks = listen(move |mut c| {
        let mut hello = [0; 2];
        c.read_exact(&mut hello).unwrap();
        c.read_exact(&mut vec![0; hello[1] as usize]).unwrap();
        c.write_all(&[5, 0]).unwrap();
        let mut wish = [0; 5];
        c.read_exact(&mut wish).unwrap();
        assert_eq!(wish[3], 3, "a name, not an address");
        c.read_exact(&mut vec![0; wish[4] as usize + 2]).unwrap();
        c.write_all(&[5, 0, 0, 1, 0, 0, 0, 0, 0, 0]).unwrap();
        both_ways(c, TcpStream::connect(("127.0.0.1", target)).unwrap());
    });
    let refusing = listen(|mut c| {
        request(&mut c);
        c.write_all(b"HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\n\r\n").unwrap();
    });
    let ask = |proxy: String| Client::new("https://git.example", &trusting(&ca), move |n| (n == "HTTPS_PROXY").then(|| proxy.clone()))?.get("/", &[]).map(|a| a.body);
    let works = Ok(b"ok".to_vec());
    assert_eq!(ask(format!("http://127.0.0.1:{http}")), works);
    assert_eq!(ask(format!("127.0.0.1:{http}")), works);
    assert_eq!(*seen.lock().unwrap(), ["CONNECT git.example:443 HTTP/1.1"; 2]);
    assert_eq!(ask(format!("socks5h://127.0.0.1:{socks}")), works);
    assert_eq!(ask(format!("http://127.0.0.1:{refusing}")), Err(Failure::Unreachable("the proxy refuses")));
    assert_eq!(ask("what is this".into()), Err(Failure::Unreachable("the address of the proxy does not work")));
}

/// `GITEA_INTERNAL_URL` leads there directly.
#[test]
fn no_proxy_for_the_internal_address() {
    let s = server(None, ok);
    let c = Client::new(&format!("http://localhost:{}/gitea", s.port), &Authorities::usual(), |_| Some("http://127.0.0.1:1".into())).unwrap();
    assert_eq!(c.get("/api/v1/token", &[]).unwrap().body, b"ok");
    assert!(s.seen()[0].starts_with("GET /gitea/api/v1/token "));
}
