use crate::{
    gitea::{AccessError, GiteaError},
    http::Failure,
    rules::loading::LoadError,
    secret_files::SecretFile,
    state::Trouble,
};

/// Why the notifier does not work right now. The README lists the same messages. None of them contains anything secret, and no repository or title either.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Problem {
    BadSetting {
        name: &'static str,
        expected: &'static str,
    },
    MissingFile(SecretFile),
    EmptyFile(SecretFile),
    UnreadableFile(SecretFile),
    BadSetupCode,
    BadToken,
    BadCertificates(&'static str),
    StateFolder,
    Access(AccessError),
    GiteaUnreachable(String),
    GiteaCertificate,
    /// The same, but for another name.
    GiteaWrongName,
    RelayUnreachable,
    RelayBlocked,
    /// The app has not stored any settings yet.
    SettingsMissing,
    SettingsUnreadable,
    SettingsTooNew,
    /// Both ways are set up.
    TwoWays,
    /// Set in `compose.yaml`, but there is an app to choose it in.
    OnlyForNtfy(&'static str),
    MissingAddress,
    BadNtfyUrl,
    BadNtfyToken,
    NtfyRefused,
    NotNtfy,
    NtfyCertificate,
    NtfyUnreachable(String),
}

impl From<GiteaError> for Problem {
    fn from(e: GiteaError) -> Self {
        match e {
            GiteaError::Access(e) => Self::Access(e),
            GiteaError::Load(e) => e.into(),
        }
    }
}
impl From<LoadError> for Problem {
    fn from(e: LoadError) -> Self {
        Self::GiteaUnreachable(match e {
            LoadError::Network(Failure::Certificate) => return Self::GiteaCertificate,
            LoadError::Network(Failure::WrongName) => return Self::GiteaWrongName,
            LoadError::Network(Failure::Unreachable(why)) => why.into(),
            LoadError::Http(code) => format!("HTTP {code}"),
            LoadError::Incomplete => "the list changed while reading it".into(),
            LoadError::TooLarge | LoadError::Network(Failure::TooLarge) => "the answer is too large".into(),
            LoadError::Unreadable | LoadError::NoAccount => "unexpected answer".into(),
        })
    }
}

impl Problem {
    /// It does not go away on its own.
    pub fn needs_someone(&self) -> bool {
        !matches!(self, Self::GiteaUnreachable(_) | Self::RelayUnreachable | Self::NtfyUnreachable(_) | Self::SettingsMissing | Self::Access(AccessError::NotGitea))
    }

    /// The word for it in the app.
    pub fn trouble(&self) -> Option<Trouble> {
        Some(match self {
            Self::Access(e) => match e {
                AccessError::Rejected => Trouble::Token,
                AccessError::TooManyScopes => Trouble::TooManyScopes,
                AccessError::MissingScopes => Trouble::MissingScopes,
                AccessError::PublicOnly => Trouble::PublicOnly,
                AccessError::TooOld(_) => Trouble::GiteaTooOld,
                AccessError::NotGitea | AccessError::InvalidAddress => Trouble::Gitea,
            },
            Self::MissingFile(SecretFile::Token) | Self::EmptyFile(SecretFile::Token) | Self::UnreadableFile(SecretFile::Token) | Self::BadToken => Trouble::Token,
            Self::GiteaUnreachable(_) | Self::GiteaCertificate | Self::GiteaWrongName => Trouble::Gitea,
            Self::SettingsUnreadable | Self::SettingsTooNew => Trouble::Settings,
            _ => return None,
        })
    }

    /// The token itself is the reason. That deserves a notification, because nothing else will arrive until someone does something.
    pub fn is_about_token(&self) -> bool {
        matches!(self.trouble(), Some(Trouble::Token | Trouble::TooManyScopes | Trouble::MissingScopes | Trouble::PublicOnly))
    }

    pub fn text(&self) -> String {
        let content = |f: &SecretFile| match f {
            SecretFile::Token => "your token from Gitea",
            SecretFile::SetupCode => "the setup code from LGTM",
            SecretFile::NtfyUrl => "the address of your ntfy topic",
            SecretFile::NtfyToken => "your access token from ntfy",
        };
        match self {
            Self::BadSetting { name, expected } => format!("{name} has a value that does not work. It has to be {expected}. Change it and start the notifier again."),
            Self::MissingFile(SecretFile::SetupCode) => {
                "Not connected to LGTM yet. If you want ntfy instead, create secrets/ntfy-url. For LGTM, run this next to compose.yaml: docker compose exec lgtm-notifier /lgtm-notifier pair".into()
            }
            Self::MissingFile(f) => format!("secrets/{} is missing. Create the file and paste {} into it.", f.name(), content(f)),
            Self::EmptyFile(f) => format!("secrets/{} is empty. Paste {} into it.", f.name(), content(f)),
            Self::UnreadableFile(f) => {
                format!("The notifier may not read secrets/{0}. Run this next to compose.yaml: chmod 755 secrets && chmod 644 secrets/{0}", f.name())
            }
            Self::BadCertificates(why) => format!("CA_FILE does not work: {why}."),
            Self::Access(AccessError::TooOld(version)) => {
                let version: String = version.chars().filter(|c| c.is_alphanumeric() || ".+-".contains(*c)).take(40).collect();
                format!("Gitea {version} is too old. The notifier needs 1.27 or newer.")
            }
            Self::GiteaUnreachable(why) => format!("Cannot read from Gitea ({why}). Trying again."),
            Self::OnlyForNtfy(name) => {
                format!("{name} only counts with ntfy. Everything else is set in LGTM. Remove it from compose.yaml. If you want ntfy instead, create secrets/ntfy-url, and delete secrets/setup-code if it is there.")
            }
            Self::NtfyUnreachable(why) => format!("Cannot send through ntfy ({why}). Trying again."),
            _ => self.fixed_text().into(),
        }
    }
    fn fixed_text(&self) -> &'static str {
        match self {
            Self::BadSetupCode => "secrets/setup-code does not hold a complete setup code. Copy it again from LGTM on your iPhone. It starts with lgtm-notifier://",
            Self::BadToken => "secrets/gitea-token does not hold a token. It has to be a single line with nothing else in it.",
            Self::StateFolder => "The notifier cannot write to its state folder. Without it, it would forget what it has already sent. Check the volume for /state.",
            Self::Access(AccessError::Rejected) => "Gitea does not accept the token. It was deleted or has expired. Create a new one and put it into secrets/gitea-token.",
            Self::Access(AccessError::TooManyScopes) => {
                "The token may do more than it should. Create one with exactly read:repository and read:issue and put it into secrets/gitea-token."
            }
            Self::Access(AccessError::MissingScopes) => "The token may do too little. Create one with exactly read:repository and read:issue and put it into secrets/gitea-token.",
            Self::Access(AccessError::PublicOnly) => "The token only sees public repositories. Create one for all repositories and put it into secrets/gitea-token.",
            Self::Access(AccessError::NotGitea) => "There is no Gitea at the address, or something in front of it answers instead.",
            Self::Access(AccessError::InvalidAddress) => "The address of Gitea in the setup code does not work. Create a new setup code in LGTM and connect again.",
            Self::GiteaCertificate => "Cannot connect to Gitea securely, probably because of its certificate. If you have your own certificate authority, set CA_FILE.",
            Self::GiteaWrongName => {
                "Cannot connect to Gitea securely, probably because of its certificate (it does not list this name as a subject alternative name). If you have your own certificate authority, set CA_FILE."
            }
            Self::RelayUnreachable => "Cannot reach the relay. Without it nothing can be sent. Trying again.",
            Self::RelayBlocked => "The relay has blocked this device. Asking again once a day.",
            Self::SettingsMissing => "LGTM has not stored any settings yet. Open the app on your iPhone.",
            Self::SettingsUnreadable => "Cannot read the settings from LGTM. Open the app on your iPhone. If that does not help, create a new setup code there and connect again.",
            Self::SettingsTooNew => "LGTM is newer than this notifier. Update the notifier.",
            Self::TwoWays => "secrets/ holds both setup-code and ntfy-url. Delete the one you do not want. Until then nothing is sent.",
            Self::MissingAddress => "GITEA_URL is missing. With ntfy, the address of your Gitea belongs into compose.yaml, for example https://git.example.com",
            Self::BadNtfyUrl => "secrets/ntfy-url does not hold the address of a topic. It has to look like https://ntfy.sh/your-topic, and some names are taken by ntfy itself.",
            Self::BadNtfyToken => "secrets/ntfy-token does not hold a login. It has to be an access token that starts with tk_, or name:password, on a single line.",
            Self::NtfyRefused => "ntfy does not let the notifier send to this topic. Put a token that may write to it into secrets/ntfy-token. Trying again once an hour.",
            Self::NotNtfy => "There is no ntfy at the address in secrets/ntfy-url, or something in front of it answers instead. Trying again once an hour.",
            Self::NtfyCertificate => "Cannot connect to ntfy securely, probably because of its certificate. If you have your own certificate authority, set CA_FILE.",
            _ => unreachable!("these have a part that differs"),
        }
    }
}
