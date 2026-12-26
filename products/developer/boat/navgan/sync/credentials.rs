use core::iter;
use core::time::Duration;
use std::path::Path;
use std::process::Command;

use data_encoding::HEXLOWER;
use rasm_worktrees::identity;

use crate::transport::{output, text};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum TokenSource {
    None,
    Gh,
}

impl TokenSource {
    #[must_use]
    fn fetch(self) -> Option<String> {
        match self {
            Self::None => None,
            Self::Gh => {
                let mut gh = Command::new("gh");
                gh.args(["auth", "token", "--hostname", "github.com"]);
                output(gh, &[], "reading the GitHub token", Duration::from_secs(10)).ok().filter(|ran| ran.status.success()).map(|ran| text(&ran.stdout))
            }
        }
        .filter(|token| usable(token))
    }
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub(crate) struct RunCredentials {
    git_name: Option<String>,
    git_email: Option<String>,
    pub github_token: Option<String>,
    pub passed: Vec<(String, String)>,
}

impl RunCredentials {
    #[must_use]
    pub(crate) fn gather(root: &Path, token: TokenSource, passed: Vec<(String, String)>) -> Self {
        let [git_name, git_email] = identity(root);
        Self { git_name, git_email, github_token: token.fetch(), passed }
    }

    #[must_use]
    pub(crate) const fn has_identity(&self) -> bool { self.git_name.is_some() || self.git_email.is_some() }

    pub(super) fn header(&self) -> String {
        let printable = |value: &&String| !value.trim().is_empty() && !value.chars().any(char::is_control);
        let named = [("git-name", self.git_name.as_ref()), ("git-email", self.git_email.as_ref()), ("github-token", self.github_token.as_ref().filter(|token| usable(token)))];
        let named = named.into_iter().filter_map(|(key, value)| Some(format!("{key} {}\n", value.filter(printable)?)));
        let passed = self.passed.iter().map(|(name, value)| format!("env {name} {}\n", HEXLOWER.encode(value.as_bytes())));
        named.chain(passed).chain(iter::once("\n".to_owned())).collect()
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn usable(token: &str) -> bool { !token.is_empty() && token.bytes().all(|byte| byte.is_ascii_graphic()) }
