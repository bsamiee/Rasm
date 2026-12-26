use core::time::Duration;
use std::error::Report;
use std::path::Path;
use std::process::Command;

use data_encoding::HEXLOWER;
use itertools::Itertools as _;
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
                match output(gh, &[], "reading the GitHub token", Duration::from_secs(10)) {
                    Ok(ran) => ran.status.success().then(|| text(&ran.stdout)),
                    Err(error) => {
                        tracing::debug!(error = %Report::new(&error), "GitHub credentials unavailable");
                        None
                    }
                }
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
        let [git_name, git_email] = identity(root).unwrap_or_else(|error| {
            tracing::debug!(error = %Report::new(&error), "Git identity unavailable");
            [None, None]
        });
        Self { git_name, git_email, github_token: token.fetch(), passed }
    }

    #[must_use]
    pub(crate) const fn has_identity(&self) -> bool { self.git_name.is_some() || self.git_email.is_some() }

    pub(super) fn header(&self) -> Vec<u8> {
        let printable = |value: &&String| !value.trim().is_empty() && !value.chars().any(char::is_control);
        let named = [("git-name", self.git_name.as_ref()), ("git-email", self.git_email.as_ref()), ("github-token", self.github_token.as_ref().filter(|token| usable(token)))];
        let named = named.into_iter().filter_map(|(key, value)| Some((key, value.filter(printable)?))).format_with("", |(key, value), out| out(&format_args!("{key} {value}\n")));
        let passed = self.passed.iter().format_with("", |(name, value), out| out(&format_args!("env {name} {}\n", HEXLOWER.encode_display(value.as_bytes()))));
        format!("{named}{passed}\n").into_bytes()
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn usable(token: &str) -> bool { !token.is_empty() && token.bytes().all(|byte| byte.is_ascii_graphic()) }
