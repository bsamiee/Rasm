use core::num::NonZero;
use std::collections::BTreeMap;
use std::io;
use std::path::PathBuf;

use etcetera::HomeDirError;
use nutype::nutype;
use rasm_boat::MachineSize;
use rasm_settings::LoadError;
use rasm_worktrees::History;
use serde::{Deserialize, Serialize};
use serde_with::DeserializeFromStr;

use crate::paths::HOME;

// --- [VALUES] --------------------------------------------------------------------------

const MAX_NAME_LENGTH: usize = 41;

// --- [TYPES] ---------------------------------------------------------------------------

#[nutype(validate(with = named, error = NameError), derive(Debug, Clone, Display, FromStr), derive_unchecked(DeserializeFromStr))]
pub(crate) struct ProjectName(String);

#[derive(Debug, thiserror::Error)]
#[error("project name `{_0}` is invalid: use 1 to {MAX_NAME_LENGTH} lowercase letters, digits and hyphens, starting with a letter or digit")]
pub(crate) struct NameError(String);

#[derive(Debug, Clone, Deserialize)]
pub(crate) struct Config {
    pub project: Project,
    #[serde(default)]
    pub sandbox: Sandbox,
    #[serde(default)]
    pub sync: Sync,
    #[serde(default)]
    pub run: Run,
    #[serde(default)]
    pub setup: Vec<Step>,
    #[serde(default)]
    pub ensure: Vec<Step>,
    #[serde(default)]
    pub service: Vec<ServiceConfig>,
    #[serde(default)]
    pub base: Base,
}

#[derive(Debug, Clone, Deserialize)]
pub(crate) struct Project {
    pub name: ProjectName,
}

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(default)]
pub(crate) struct Sandbox {
    pub machine: Option<MachineSize>,
    pub environment: Option<String>,
}

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(default)]
pub(crate) struct Sync {
    pub history: History,
}

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(default)]
pub(crate) struct Run {
    pub env: BTreeMap<String, String>,
    pass_env: Vec<EnvironmentSelector>,
    pub local: Vec<String>,
    pub own: Vec<String>,
    pub script: Option<String>,
    pub github_token: bool,
    pub shards: BTreeMap<String, Shards>,
}

impl Run {
    pub(super) fn passes(&self, name: &str) -> bool {
        self.pass_env.iter().any(|selector| match selector {
            EnvironmentSelector::Exact(stated) => name == stated,
            EnvironmentSelector::Prefix(prefix) => name.starts_with(prefix),
        })
    }
}

#[derive(Debug, Clone, Deserialize)]
#[serde(from = "String")]
enum EnvironmentSelector {
    Exact(String),
    Prefix(String),
}

impl From<String> for EnvironmentSelector {
    fn from(mut value: String) -> Self {
        match value.strip_suffix('*').map(str::len) {
            Some(length) => {
                value.truncate(length);
                Self::Prefix(value)
            }
            None => Self::Exact(value),
        }
    }
}

#[derive(Debug, Clone, Deserialize)]
#[serde(untagged)]
pub(crate) enum Shards {
    Stated(Vec<Vec<String>>),
    Counted(Vec<String>),
}

#[derive(Debug, Clone, Deserialize, Serialize)]
pub(crate) struct Step {
    pub name: String,
    #[serde(default)]
    pub key_files: Vec<String>,
    #[serde(default)]
    key_checkout: bool,
    pub check: Option<String>,
    pub run: String,
    pub timeout_seconds: Option<NonZero<u32>>,
}

#[derive(Debug, Clone, Deserialize, Serialize)]
pub(crate) struct ServiceConfig {
    pub name: String,
    pub start: String,
    pub check: String,
}

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(default)]
pub(crate) struct Base {
    pub max_age_hours: Option<u64>,
    pub warm: Option<String>,
    pub stale_inputs: Vec<String>,
}

#[derive(Debug, thiserror::Error)]
pub(crate) enum SettingsError {
    #[error("{HOME} must be an absolute path, got {}", _0.display())]
    RelativeHome(PathBuf),
    #[error("cannot find the home directory, set HOME or {HOME}")]
    NoHome(#[from] HomeDirError),
    #[error(transparent)]
    Read(#[from] io::Error),
    #[error(transparent)]
    Decode(#[from] LoadError),
    #[error("{} does not exist", _0.display())]
    Missing(PathBuf),
    #[error("[account] machine `{machine}` cannot join the project name")]
    Machine { machine: String, source: NameError },
}

impl From<&SettingsError> for &'static str {
    fn from(value: &SettingsError) -> Self {
        match value {
            SettingsError::Read(_) => "io",
            SettingsError::RelativeHome(_) | SettingsError::NoHome(_) | SettingsError::Decode(_) | SettingsError::Missing(_) | SettingsError::Machine { .. } => "config",
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn named(name: &str) -> Result<(), NameError> {
    match name.as_bytes() {
        [b'a'..=b'z' | b'0'..=b'9', rest @ ..] if rest.len() < MAX_NAME_LENGTH && rest.iter().all(|byte| matches!(byte, b'a'..=b'z' | b'0'..=b'9' | b'-')) => Ok(()),
        _ => Err(NameError(name.to_owned())),
    }
}
