//! Servers in this process, with certificates of their own.
#![allow(dead_code)]

use lgtm_notifier::authorities::Authorities;
use openssl::{
    asn1::Asn1Time,
    bn::BigNum,
    ec::{EcGroup, EcKey},
    hash::MessageDigest,
    nid::Nid,
    pkey::{PKey, Private},
    ssl::{SslAcceptor, SslMethod},
    x509::{
        X509, X509NameBuilder,
        extension::{BasicConstraints, SubjectAlternativeName},
    },
};
use std::{
    io::{Read, Write},
    net::{TcpListener, TcpStream},
    sync::{Arc, Mutex},
    thread,
};

// MARK: Certificates

pub struct Certificate {
    x509: X509,
    key: PKey<Private>,
    /// The server shows these as well.
    pub with: Vec<X509>,
}
/// `ca`: what the certificate says about itself. `None`: nothing.
pub fn certificate(name: &str, in_san: bool, ca: Option<bool>, days: (i64, i64), signer: Option<&Certificate>) -> Certificate {
    let group = EcGroup::from_curve_name(Nid::X9_62_PRIME256V1).unwrap();
    let key = PKey::from_ec_key(EcKey::generate(&group).unwrap()).unwrap();
    let mut subject = X509NameBuilder::new().unwrap();
    subject.append_entry_by_text("CN", name).unwrap();
    let subject = subject.build();
    let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_secs() as i64;
    let time = |d: i64| Asn1Time::from_unix(now + d * 86_400).unwrap();
    let mut b = X509::builder().unwrap();
    b.set_version(2).unwrap();
    b.set_serial_number(&BigNum::from_u32(1 + signer.is_some() as u32).unwrap().to_asn1_integer().unwrap()).unwrap();
    b.set_subject_name(&subject).unwrap();
    b.set_issuer_name(signer.map_or(&*subject, |s| s.x509.subject_name())).unwrap();
    b.set_not_before(&time(days.0)).unwrap();
    b.set_not_after(&time(days.1)).unwrap();
    b.set_pubkey(&key).unwrap();
    if let Some(ca) = ca {
        let mut c = BasicConstraints::new();
        c.critical();
        if ca {
            c.ca();
        }
        b.append_extension(c.build().unwrap()).unwrap();
    }
    if in_san {
        let san = SubjectAlternativeName::new().dns(name).build(&b.x509v3_context(None, None)).unwrap();
        b.append_extension(san).unwrap();
    }
    b.sign(signer.map_or(&key, |s| &s.key), MessageDigest::sha256()).unwrap();
    Certificate { x509: b.build(), key, with: vec![] }
}
pub const VALID: (i64, i64) = (-1, 30);
/// The certificate of a server, and the authority in between that has signed it.
pub fn with_one_between(root: &Certificate) -> (Certificate, Certificate) {
    let between = certificate("In between", false, Some(true), VALID, Some(root));
    let mut server = certificate("localhost", true, Some(false), VALID, Some(&between));
    server.with = vec![between.x509.clone()];
    (server, between)
}
pub fn authority() -> Certificate {
    certificate("Own authority", false, Some(true), VALID, None)
}
pub fn pem(c: &Certificate) -> Vec<u8> {
    c.x509.to_pem().unwrap()
}
pub fn key_pem(c: &Certificate) -> Vec<u8> {
    c.key.private_key_to_pem_pkcs8().unwrap()
}
/// As someone would write it into the file for `CA_FILE`.
pub fn trusting(c: &Certificate) -> Authorities {
    let f = std::env::temp_dir().join(format!("lgtm-{}.crt", lgtm_notifier::keys::base64url(lgtm_notifier::keys::random::<9>())));
    std::fs::write(&f, pem(c)).unwrap();
    let a = Authorities::with_own(&f).unwrap();
    std::fs::remove_file(f).unwrap();
    a
}

// MARK: Servers

pub type Seen = Arc<Mutex<Vec<String>>>;
pub trait Stream: Read + Write {}
impl<T: Read + Write> Stream for T {}

pub struct Server {
    pub port: u16,
    /// Head and body of every request.
    pub seen: Seen,
}
/// The head and as much of the body as it announces.
pub fn request(s: &mut dyn Stream) -> Option<String> {
    let (mut text, mut byte) = (Vec::new(), [0]);
    while !text.ends_with(b"\r\n\r\n") {
        if s.read(&mut byte).ok()? == 0 {
            return None;
        }
        text.push(byte[0]);
    }
    let head = String::from_utf8(text).unwrap();
    let length = head.lines().find_map(|l| l.to_lowercase().strip_prefix("content-length: ").map(|n| n.parse().unwrap())).unwrap_or(0);
    let mut body = vec![0; length];
    s.read_exact(&mut body).ok()?;
    // Each byte as one character, so that nothing gets lost if it is not text.
    Some(head + &body.into_iter().map(char::from).collect::<String>())
}
pub fn listen(serve: impl Fn(TcpStream) + Send + Sync + 'static) -> u16 {
    let l = TcpListener::bind("127.0.0.1:0").unwrap();
    let (port, serve) = (l.local_addr().unwrap().port(), Arc::new(serve));
    thread::spawn(move || {
        for c in l.incoming().flatten() {
            let serve = serve.clone();
            thread::spawn(move || serve(c));
        }
    });
    port
}
/// `answer` writes to the connection and says whether it stays open.
pub fn server(identity: Option<&Certificate>, answer: impl Fn(&str, &mut dyn Stream) -> bool + Send + Sync + 'static) -> Server {
    let seen = Seen::default();
    let log = seen.clone();
    let acceptor = identity.map(|c| {
        let mut b = SslAcceptor::mozilla_intermediate(SslMethod::tls_server()).unwrap();
        b.set_certificate(&c.x509).unwrap();
        b.set_private_key(&c.key).unwrap();
        c.with.iter().for_each(|w| b.add_extra_chain_cert(w.clone()).unwrap());
        b.build()
    });
    let port = listen(move |c| {
        let mut s: Box<dyn Stream> = match &acceptor {
            Some(a) => match a.accept(c) {
                Ok(s) => Box::new(s),
                Err(_) => return,
            },
            None => Box::new(c),
        };
        while let Some(r) = request(&mut *s) {
            // Before the answer, because the test goes on as soon as it is there.
            log.lock().unwrap().push(r.clone());
            if !answer(&r, &mut *s) {
                break;
            }
        }
    });
    Server { port, seen }
}
impl Server {
    pub fn seen(&self) -> Vec<String> {
        self.seen.lock().unwrap().clone()
    }
}

// MARK: Answers

pub struct Request {
    pub method: String,
    /// Without the query.
    pub path: String,
    pub query: Vec<(String, String)>,
    head: String,
    pub body: Vec<u8>,
}
impl Request {
    /// Without a connection.
    pub fn made(method: &str, path: &str, credential: &str, body: &str) -> Self {
        Self::read(&format!("{method} {path} HTTP/1.1\r\nAuthorization: Bearer {credential}\r\n\r\n{body}"))
    }
    fn read(text: &str) -> Self {
        let (head, body) = text.split_once("\r\n\r\n").unwrap();
        let mut line = head.split(' ');
        let (method, target) = (line.next().unwrap(), line.next().unwrap());
        let (path, query) = target.split_once('?').unwrap_or((target, ""));
        let query = query.split('&').filter_map(|q| q.split_once('=')).map(|(k, v)| (k.into(), v.into())).collect();
        Self { method: method.into(), path: path.into(), query, head: head.into(), body: body.chars().map(|c| c as u8).collect() }
    }
    pub fn header(&self, name: &str) -> Option<&str> {
        self.head.lines().filter_map(|l| l.split_once(": ")).find(|(k, _)| k.eq_ignore_ascii_case(name)).map(|(_, v)| v)
    }
    pub fn value(&self, name: &str) -> Option<&str> {
        self.query.iter().find(|(k, _)| k == name).map(|(_, v)| v.as_str())
    }
}
/// A status of zero closes the connection without an answer.
#[derive(Clone, Debug, Default)]
pub struct Reply {
    pub status: u16,
    pub headers: Vec<(&'static str, String)>,
    pub body: Vec<u8>,
}
pub fn reply(status: u16, body: impl Into<Vec<u8>>) -> Reply {
    Reply { status, headers: vec![], body: body.into() }
}
impl Reply {
    pub fn with(mut self, name: &'static str, value: impl ToString) -> Self {
        self.headers.push((name, value.to_string()));
        self
    }
}
pub fn answering(identity: Option<&Certificate>, answer: impl Fn(&Request) -> Reply + Send + Sync + 'static) -> Server {
    server(identity, move |text, s| {
        let r = answer(&Request::read(text));
        if r.status == 0 {
            return false;
        }
        let headers: String = r.headers.iter().map(|(k, v)| format!("{k}: {v}\r\n")).collect();
        // These two never have a body.
        let length = if [204, 304].contains(&r.status) { String::new() } else { format!("Content-Length: {}\r\n", r.body.len()) };
        s.write_all(&[format!("HTTP/1.1 {} x\r\n{headers}{length}\r\n", r.status).as_bytes(), &r.body].concat()).is_ok()
    })
}
impl Server {
    /// How many requests there were for a path that ends like this.
    pub fn count(&self, suffix: &str) -> usize {
        self.seen().iter().filter(|r| Request::read(r).path.ends_with(suffix)).count()
    }
    pub fn requests(&self) -> Vec<Request> {
        self.seen().iter().map(|r| Request::read(r)).collect()
    }
}
