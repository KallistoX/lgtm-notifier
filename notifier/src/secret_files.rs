use crate::{
    ntfy::{Login, Topic},
    problem::Problem,
    setup_code::SetupCode,
};
use std::{fs, io::ErrorKind, path::PathBuf};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SecretFile {
    Token,
    SetupCode,
    NtfyUrl,
    NtfyToken,
}
impl SecretFile {
    pub fn name(self) -> &'static str {
        match self {
            Self::Token => "gitea-token",
            Self::SetupCode => "setup-code",
            Self::NtfyUrl => "ntfy-url",
            Self::NtfyToken => "ntfy-token",
        }
    }
}

/// Read again before every look. So a new token works without a restart.
pub struct SecretFiles(pub PathBuf);

impl SecretFiles {
    pub fn setup_code(&self) -> Result<SetupCode, Problem> {
        SetupCode::parse(&self.read(SecretFile::SetupCode)?).ok_or(Problem::BadSetupCode)
    }
    /// Also `true` if it is only unreadable. An empty one does not count.
    pub fn has(&self, file: SecretFile) -> bool {
        !matches!(self.read(file), Err(Problem::MissingFile(_) | Problem::EmptyFile(_)))
    }
    pub fn topic(&self) -> Result<Topic, Problem> {
        Topic::parse(&self.read(SecretFile::NtfyUrl)?).ok_or(Problem::BadNtfyUrl)
    }
    /// `None`: the server does not need one.
    pub fn login(&self) -> Result<Option<Login>, Problem> {
        if !self.has(SecretFile::NtfyToken) {
            return Ok(None);
        }
        Login::parse(&self.read(SecretFile::NtfyToken)?).ok_or(Problem::BadNtfyToken).map(Some)
    }
    pub fn token(&self) -> Result<String, Problem> {
        // A line break in the middle would end up in the request header.
        Some(self.read(SecretFile::Token)?).filter(|t| t.bytes().all(|b| b.is_ascii_graphic())).ok_or(Problem::BadToken)
    }

    fn read(&self, file: SecretFile) -> Result<String, Problem> {
        let content = fs::read(self.0.join(file.name())).map_err(|e| match e.kind() {
            ErrorKind::NotFound => Problem::MissingFile(file),
            // Also if the folder is locked, or if Docker made a folder out of a file that was missing.
            _ => Problem::UnreadableFile(file),
        })?;
        Some(String::from_utf8_lossy(&content).trim().to_owned()).filter(|t| !t.is_empty()).ok_or(Problem::EmptyFile(file))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn what_can_be_wrong() {
        let files = SecretFiles(std::env::temp_dir().join(format!("lgtm-{}", crate::keys::base64url(crate::keys::random::<9>()))));
        assert_eq!(files.token(), Err(Problem::MissingFile(SecretFile::Token)));
        fs::create_dir(&files.0).unwrap();
        assert_eq!(files.setup_code().err(), Some(Problem::MissingFile(SecretFile::SetupCode)));
        for (content, expected) in [
            (&b" abc\r\n"[..], Ok("abc".to_owned())),
            (b"", Err(Problem::EmptyFile(SecretFile::Token))),
            (b" \n", Err(Problem::EmptyFile(SecretFile::Token))),
            (b"a\nb", Err(Problem::BadToken)),
            (b"a b", Err(Problem::BadToken)),
            ("a\u{e9}".as_bytes(), Err(Problem::BadToken)),
            (b"a\xff", Err(Problem::BadToken)),
        ] {
            fs::write(files.0.join("gitea-token"), content).unwrap();
            assert_eq!(files.token(), expected);
        }
        fs::create_dir(files.0.join("setup-code")).unwrap();
        assert_eq!(files.setup_code().err(), Some(Problem::UnreadableFile(SecretFile::SetupCode)));
        fs::remove_dir_all(&files.0).unwrap();
    }
}
