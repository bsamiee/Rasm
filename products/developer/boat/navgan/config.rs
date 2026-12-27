use core::num::NonZero;
use std::collections::BTreeMap;
use std::path::PathBuf;

use etcetera::HomeDirError;
use itertools::Itertools as _;
use nonempty_collections::NEVec;
use nutype::nutype;
use rasm_boat::MachineSize;
use rasm_boat::snapshots::SavedSnapshot;
use rasm_settings::DocumentError;
use rasm_worktrees::History;
use serde::{Deserialize, Serialize};

use crate::paths::HOME;

// --- [VALUES] --------------------------------------------------------------------------

pub(crate) const NAME_PREFIX: &str = "bp-";
pub(crate) const MAX_NAME_LENGTH: usize = SavedSnapshot::MAX_NAME_LENGTH - NAME_PREFIX.len();

// --- [TYPES] ---------------------------------------------------------------------------

#[nutype(validate(with = named, error = NameError), derive(Debug, Clone, AsRef, Display, Deserialize))]
pub(crate) struct ProjectName(String);

#[derive(Debug, thiserror::Error)]
#[error("project name `{_0}` is invalid: use 1 to {MAX_NAME_LENGTH} lowercase letters, digits and hyphens, starting with a letter or digit")]
pub(crate) struct NameError(String);

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(default)]
pub(crate) struct Config {
    pub project: Option<Project>,
    pub sandbox: Sandbox,
    pub sync: Sync,
    pub run: Run,
    pub setup: Vec<Step>,
    pub ensure: Vec<Step>,
    pub service: Vec<ServiceConfig>,
    pub base: Base,
}

impl Config {
    pub(crate) const fn has_preparation(&self) -> bool { !self.setup.is_empty() || !self.ensure.is_empty() }

    pub(crate) fn uses_base(&self) -> bool { self.base != Base::default() || !self.setup.is_empty() || self.shared_ensure().next().is_some() }

    pub(crate) fn shared_ensure(&self) -> impl Iterator<Item = &Step> { self.ensure.iter().filter(|step| !step.key_checkout) }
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
    pub remote: Option<String>,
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
        !name.starts_with("NAVGAN")
            && !name.starts_with("BOAT_")
            && name.as_bytes().first().is_some_and(|byte| byte.is_ascii_alphabetic() || *byte == b'_')
            && name.bytes().all(|byte| byte.is_ascii_alphanumeric() || byte == b'_')
            && self.pass_env.iter().any(|selector| match selector {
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
    fn from(value: String) -> Self {
        match value.strip_suffix('*') {
            Some(prefix) => Self::Prefix(prefix.to_owned()),
            None => Self::Exact(value),
        }
    }
}

#[derive(Debug, Clone, Deserialize)]
#[serde(untagged)]
pub(crate) enum Shards {
    Explicit(Vec<Vec<String>>),
    Adaptive(Vec<String>),
}

#[derive(Debug, Clone, Deserialize, Serialize)]
pub(crate) struct Step {
    name: String,
    #[serde(default)]
    pub key_files: Vec<String>,
    #[serde(default)]
    pub key_checkout: bool,
    check: Option<String>,
    run: String,
    #[serde(default = "step_timeout")]
    timeout_seconds: NonZero<u32>,
}

#[derive(Debug, Clone, Deserialize, Serialize)]
pub(crate) struct ServiceConfig {
    pub name: String,
    pub start: String,
    pub check: String,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Deserialize)]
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
    Document(#[from] DocumentError),
    #[error("{}", .0.iter().format("\n"))]
    Layers(NEVec<DocumentError>),
    #[error(transparent)]
    Name(#[from] NameError),
}

impl From<&SettingsError> for &'static str {
    fn from(value: &SettingsError) -> Self {
        let io_kind = |error: &DocumentError| match error {
            DocumentError::File(source) | DocumentError::Write { source, .. } => Some(source.kind()),
            DocumentError::Parse { .. } | DocumentError::Decode { .. } | DocumentError::Encode { .. } => None,
        };
        match value {
            SettingsError::Document(error) => io_kind(error),
            SettingsError::Layers(errors) => errors.iter().find_map(io_kind),
            SettingsError::RelativeHome(_) | SettingsError::NoHome(_) | SettingsError::Name(_) => None,
        }
        .map_or("config", |_| "io")
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const fn step_timeout() -> NonZero<u32> { const { NonZero::new(600).unwrap() } }

fn named(name: &str) -> Result<(), NameError> {
    (name.len() <= MAX_NAME_LENGTH && name.as_bytes().first().is_some_and(u8::is_ascii_alphanumeric) && name.bytes().all(|byte| byte.is_ascii_lowercase() || byte.is_ascii_digit() || byte == b'-'))
        .then_some(())
        .ok_or_else(|| NameError(name.to_owned()))
}
