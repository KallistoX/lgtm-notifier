//! The one way to the network. Follows no redirect, because that would receive the token or the setup code as well.

use crate::{
    VERSION,
    authorities::Authorities,
    proxy,
    tls::{Tls, WRONG_NAME},
};
use std::{
    io::{self, Read},
    time::Duration,
};
use ureq::{
    Agent, Body, Error, Proxy, Timeout,
    config::Config,
    http::{HeaderMap, Method, Request, Response, Uri},
    unversioned::{
        resolver::DefaultResolver,
        transport::{Connector, DefaultConnector},
    },
};

/// Of an answer, unpacked. It takes effect while loading.
pub const LIMIT: usize = 8 << 20;

/// For one server. Keeps connections open for the next request.
pub struct Client {
    agent: Agent,
    base: String,
}

pub struct Answer {
    pub status: u16,
    pub headers: HeaderMap,
    pub body: Vec<u8>,
}

impl Answer {
    pub fn header(&self, name: &str) -> Option<&str> {
        self.headers.get(name)?.to_str().ok()
    }
}

/// None of them contains an address.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Failure {
    /// Says why, for a line in the log.
    Unreachable(&'static str),
    /// Nobody knows whether this is the right server.
    Certificate,
    /// The certificate is for another name, or has its name only in the old field `CN`.
    WrongName,
    TooLarge,
}

impl Client {
    /// `base`: `https://host[:port]`, or for `GITEA_INTERNAL_URL` also http and with a path, without a slash at the end.
    pub fn new(base: &str, authorities: &Authorities, environment: impl Fn(&str) -> Option<String>) -> Result<Self, Failure> {
        let tls = Tls::new(authorities).map_err(|_| Failure::Certificate)?;
        let connector = DefaultConnector::default().chain(tls);
        Ok(Self { agent: Agent::with_parts(config(base, environment)?, connector, DefaultResolver::default()), base: base.to_owned() })
    }

    pub fn get(&self, path: &str, headers: &[(&str, &str)]) -> Result<Answer, Failure> {
        self.send(Method::GET, path, headers, None)
    }

    /// `path` starts with a slash. Something in it that does not belong into an address or a header is an error, it never gets sent.
    pub fn send(&self, method: Method, path: &str, headers: &[(&str, &str)], body: Option<&[u8]>) -> Result<Answer, Failure> {
        let mut request = Request::builder().method(method).uri(format!("{}{path}", self.base)).header("Accept-Language", "en");
        for (name, value) in headers {
            request = request.header(*name, *value);
        }
        let answer = match body {
            Some(d) => request.body(d).map(|r| self.agent.run(r)),
            None => request.body(()).map(|r| self.agent.run(r)),
        };
        read(answer.map_err(|_| Failure::Unreachable("not a valid request"))?.map_err(failure)?)
    }
}

fn config(base: &str, environment: impl Fn(&str) -> Option<String>) -> Result<Config, Failure> {
    let uri: Uri = base.parse().map_err(|_| Failure::Unreachable("not a valid address"))?;
    let secure = uri.scheme_str() == Some("https");
    let proxy = uri.host().filter(|_| secure).and_then(|h| proxy::for_host(h, environment));
    let proxy = proxy.map(|p| Proxy::new(&p)).transpose().map_err(|_| Failure::Unreachable("the address of the proxy does not work"))?;
    Ok(Agent::config_builder()
        .max_redirects(0)
        .http_status_as_error(false)
        // Without this, `ureq` would look for one by its own rules.
        .proxy(proxy)
        .user_agent(format!("lgtm-notifier/{VERSION}"))
        // If the first address of a server leads nowhere, usually IPv6, two thirds of this pass before the next one gets its turn.
        .timeout_connect(Some(Duration::from_secs(6)))
        .timeout_recv_response(Some(Duration::from_secs(15)))
        .timeout_per_read(Some(Duration::from_secs(15)))
        .timeout_global(Some(Duration::from_secs(60)))
        .build())
}

fn read(answer: Response<Body>) -> Result<Answer, Failure> {
    let (head, body) = answer.into_parts();
    let mut content = Vec::new();
    body.into_reader().take(LIMIT as u64 + 1).read_to_end(&mut content).map_err(|e| failure(e.into()))?;
    if content.len() > LIMIT {
        return Err(Failure::TooLarge);
    }
    Ok(Answer { status: head.status.as_u16(), headers: head.headers, body: content })
}

fn failure(e: Error) -> Failure {
    Failure::Unreachable(match e {
        Error::Tls(WRONG_NAME) => return Failure::WrongName,
        Error::Tls(_) => return Failure::Certificate,
        Error::HostNotFound => "unknown host",
        Error::Timeout(Timeout::Connect | Timeout::Resolve) => "no connection in time",
        Error::Timeout(_) => "no answer in time",
        Error::ConnectProxyFailed(_) | Error::InvalidProxyUrl => "the proxy refuses",
        Error::Io(e) => match e.kind() {
            io::ErrorKind::ConnectionRefused => "connection refused",
            io::ErrorKind::TimedOut => "no answer in time",
            // There is no kind for it.
            _ if e.to_string().starts_with("failed to lookup address") => "unknown host",
            _ => "network error",
        },
        _ => "unexpected answer",
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{
        io::Write,
        net::{SocketAddr, TcpListener, TcpStream},
        time::Instant,
    };
    use ureq::unversioned::{
        resolver::{ResolvedSocketAddrs, Resolver},
        transport::NextTimeout,
    };

    #[derive(Debug)]
    struct Fixed(Vec<SocketAddr>);
    impl Resolver for Fixed {
        fn resolve(&self, _: &Uri, _: &Config, _: NextTimeout) -> Result<ResolvedSocketAddrs, Error> {
            let mut all = self.empty();
            self.0.iter().for_each(|a| all.push(*a));
            Ok(all)
        }
    }

    /// Like IPv6 that leads nowhere: nobody answers, and nobody refuses either.
    #[test]
    fn the_first_address_swallows_everything() {
        let dead = TcpListener::bind("127.0.0.1:0").unwrap();
        // Once nobody picks up and the queue is full, Linux leaves new connections without an answer.
        let mut queue = Vec::new();
        while let Ok(c) = TcpStream::connect_timeout(&dead.local_addr().unwrap(), Duration::from_millis(200)) {
            queue.push(c);
        }
        let alive = TcpListener::bind("127.0.0.1:0").unwrap();
        let addresses = vec![dead.local_addr().unwrap(), alive.local_addr().unwrap()];
        std::thread::spawn(move || {
            let (mut c, _) = alive.accept().unwrap();
            let _ = c.read(&mut [0; 4096]);
            c.write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok").unwrap();
        });
        let config = config("http://push.test", |_| None).unwrap();
        let client = Client { agent: Agent::with_parts(config, DefaultConnector::default(), Fixed(addresses)), base: "http://push.test".into() };
        let start = Instant::now();
        assert_eq!(client.get("/", &[]).unwrap().body, b"ok");
        assert!(start.elapsed() > Duration::from_secs(3) && start.elapsed() < Duration::from_secs(6), "{:?}", start.elapsed());
    }
}
