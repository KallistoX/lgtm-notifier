use openssl::x509::X509;
use std::{fs, path::Path};

/// Whom to believe who a server is: the usual authorities, built into this program, and the one from `CA_FILE`. That file may also hold the certificate of
/// a single server, or of an authority that another one stands behind.
#[derive(Clone, Debug)]
pub struct Authorities(Vec<X509>);

impl Authorities {
    pub fn usual() -> Self {
        Self(webpki_root_certs::TLS_SERVER_ROOT_CERTS.iter().map(|c| X509::from_der(c.as_ref()).expect("a test reads all of them")).collect())
    }

    /// Says what is wrong with the file, for the end of "CA_FILE does not work: ".
    pub fn with_own(file: &Path) -> Result<Self, &'static str> {
        let pem = fs::read(file).map_err(|_| "the file is missing or cannot be read")?;
        let text = String::from_utf8_lossy(&pem);
        if !text.contains("-----BEGIN CERTIFICATE-----") {
            return Err("it holds no certificate in PEM format");
        }
        // Someone took the wrong file.
        if text.contains("PRIVATE KEY") {
            return Err("it holds a private key. Use the certificate of the authority only");
        }
        let mut all = Self::usual();
        let own = X509::stack_from_pem(&pem).ok().filter(|own| !own.is_empty()).ok_or(BROKEN)?;
        all.0.extend(own);
        Ok(all)
    }

    pub(crate) fn all(&self) -> &[X509] {
        &self.0
    }
}

const BROKEN: &str = "it holds a certificate that is damaged";

#[cfg(test)]
mod tests {
    use super::*;

    fn with(content: &str) -> Result<usize, &'static str> {
        let f = std::env::temp_dir().join(format!("lgtm-{}", crate::keys::base64url(crate::keys::random::<9>())));
        fs::write(&f, content).unwrap();
        let result = Authorities::with_own(&f).map(|a| a.0.len() - Authorities::usual().0.len());
        fs::remove_file(f).unwrap();
        result
    }

    #[test]
    fn says_what_is_wrong() {
        assert!(Authorities::usual().0.len() > 100);
        assert_eq!(Authorities::with_own(Path::new("/missing")).unwrap_err(), "the file is missing or cannot be read");
        assert_eq!(with("hello"), Err("it holds no certificate in PEM format"));
        let usual = Authorities::usual();
        let pem = |c: &X509| String::from_utf8(c.to_pem().unwrap()).unwrap();
        assert_eq!(with(&format!("# first\n{}\n# second\n{}", pem(&usual.0[0]), pem(&usual.0[1]))), Ok(2));
        assert_eq!(
            with(&format!("{}-----BEGIN PRIVATE KEY-----\nAAAA\n-----END PRIVATE KEY-----\n", pem(&usual.0[0]))),
            Err("it holds a private key. Use the certificate of the authority only")
        );
        assert_eq!(with("-----BEGIN CERTIFICATE-----\nAAAA\n-----END CERTIFICATE-----\n"), Err(BROKEN));
        assert_eq!(with(&pem(&usual.0[0]).replace("-----END", "")), Err(BROKEN));
    }
}
