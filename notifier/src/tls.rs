//! https with OpenSSL. Not the way `ureq` brings along, because that one only believes a certificate if the authority at the very top is known. curl, which
//! the notifier in Swift uses, is also content with the one in between or with the server's own.

use crate::authorities::Authorities;
use openssl::{
    error::ErrorStack,
    ssl::{HandshakeError, SslConnector, SslMethod, SslStream},
    x509::{X509VerifyResult, store::X509StoreBuilder, verify::X509VerifyFlags},
};
use std::{
    fmt, io,
    io::{Read, Write},
};
use ureq::{
    Error,
    unversioned::transport::{Buffers, ConnectionDetails, Connector, Either, LazyBuffers, NextTimeout, Transport, TransportAdapter},
};

/// What `Error::Tls` says here.
pub const WRONG_NAME: &str = "wrong name";
const NOT_BELIEVED: &str = "certificate";

pub struct Tls(SslConnector);

impl Tls {
    pub fn new(authorities: &Authorities) -> Result<Self, ErrorStack> {
        let mut store = X509StoreBuilder::new()?;
        for c in authorities.all() {
            store.add_cert(c.clone())?;
        }
        store.set_flags(X509VerifyFlags::PARTIAL_CHAIN)?;
        let mut b = SslConnector::builder(SslMethod::tls_client())?;
        // Replaces what OpenSSL has found on this machine.
        b.set_cert_store(store.build());
        Ok(Self(b.build()))
    }
}
impl fmt::Debug for Tls {
    fn fmt(&self, f: &mut fmt::Formatter) -> fmt::Result {
        f.write_str("Tls")
    }
}

impl<In: Transport> Connector<In> for Tls {
    type Out = Either<In, Secured>;

    fn connect(&self, details: &ConnectionDetails, chained: Option<In>) -> Result<Option<Self::Out>, Error> {
        let Some(inner) = chained else { return Ok(None) };
        if !details.needs_tls() {
            return Ok(Some(Either::A(inner)));
        }
        let host = details.uri.host().unwrap_or_default();
        let mut below = TransportAdapter::new(inner.boxed(), details.current_time.clone());
        below.set_timeout(details.timeout);
        // An IPv6 address has brackets there, but not in the certificate.
        let stream = self.0.connect(host.trim_matches(['[', ']']), below).map_err(|e| match e {
            HandshakeError::Failure(s) | HandshakeError::WouldBlock(s) => {
                let result = s.ssl().verify_result();
                // X509_V_ERR_HOSTNAME_MISMATCH and X509_V_ERR_IP_ADDRESS_MISMATCH
                match (result, s.into_error().into_io_error()) {
                    (r, _) if [62, 64].contains(&r.as_raw()) => Error::Tls(WRONG_NAME),
                    (X509VerifyResult::OK, Ok(e)) => e.into(),
                    _ => Error::Tls(NOT_BELIEVED),
                }
            }
            HandshakeError::SetupFailure(_) => Error::Tls(NOT_BELIEVED),
        })?;
        let buffers = LazyBuffers::new(details.config.input_buffer_size(), details.config.output_buffer_size());
        Ok(Some(Either::B(Secured { buffers, stream })))
    }
}

pub struct Secured {
    buffers: LazyBuffers,
    stream: SslStream<TransportAdapter>,
}
impl Transport for Secured {
    fn buffers(&mut self) -> &mut dyn Buffers {
        &mut self.buffers
    }
    fn transmit_output(&mut self, amount: usize, timeout: NextTimeout) -> Result<(), Error> {
        self.stream.get_mut().set_timeout(timeout);
        Ok(self.stream.write_all(&self.buffers.output()[..amount])?)
    }
    fn await_input(&mut self, timeout: NextTimeout) -> Result<bool, Error> {
        self.stream.get_mut().set_timeout(timeout);
        let count = match self.stream.read(self.buffers.input_append_buf()) {
            Err(e) if e.kind() == io::ErrorKind::UnexpectedEof => 0,
            other => other?,
        };
        self.buffers.input_appended(count);
        Ok(count > 0)
    }
    fn is_open(&mut self) -> bool {
        self.stream.get_mut().get_mut().is_open()
    }
    fn is_tls(&self) -> bool {
        true
    }
}
impl fmt::Debug for Secured {
    fn fmt(&self, f: &mut fmt::Formatter) -> fmt::Result {
        f.write_str("Secured")
    }
}
