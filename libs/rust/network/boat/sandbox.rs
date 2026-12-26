use core::fmt;
use std::collections::BTreeMap;

use jiff::Timestamp;
use serde::{Deserialize, Serialize};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize, strum::Display)]
#[serde(rename_all = "lowercase")]
#[strum(serialize_all = "lowercase")]
pub enum MachineSize {
    Small,
    #[default]
    Default,
    Large,
    XLarge,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Deserialize, strum::Display, strum::IntoStaticStr)]
#[strum(serialize_all = "lowercase")]
pub enum SandboxState {
    #[serde(rename = "init", alias = "provisioning", alias = "provisioned", alias = "cloning")]
    Starting,
    #[serde(rename = "ready", alias = "idle", alias = "running")]
    Running,
    #[serde(rename = "archiving")]
    Stopping,
    #[serde(rename = "archived")]
    Stopped,
    #[serde(rename = "error")]
    Error,
    #[default]
    #[serde(rename = "cancelled")]
    Gone,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, strum::Display)]
#[serde(rename_all = "lowercase")]
#[strum(serialize_all = "lowercase")]
pub enum Health {
    Ok,
    Degraded,
    #[serde(other)]
    Unknown,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize, strum::Display)]
#[serde(from = "Option<bool>", rename_all = "snake_case")]
#[strum(serialize_all = "snake_case")]
pub enum Hydration {
    Complete,
    InProgress,
    #[default]
    Unknown,
}

impl From<Option<bool>> for Hydration {
    fn from(value: Option<bool>) -> Self {
        match value {
            Some(true) => Self::Complete,
            Some(false) => Self::InProgress,
            None => Self::Unknown,
        }
    }
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct EnvironmentPin {
    #[serde(alias = "environment")]
    pub name: Option<String>,
    #[serde(alias = "environmentVersion")]
    pub version: Option<u64>,
}

impl EnvironmentPin {
    #[must_use]
    pub fn matches(&self, name: Option<&str>, version: Option<u64>) -> bool { self.name.as_deref() == name && version.is_none_or(|version| self.version == Some(version)) }
}

#[derive(Debug, Clone, Deserialize)]
pub struct Environment {
    pub id: String,
    pub name: String,
    #[serde(rename = "latestVersionNumber")]
    pub version: u64,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Sandbox {
    pub id: String,
    pub name: Option<String>,
    pub state: SandboxState,
    #[serde(flatten)]
    pub environment: EnvironmentPin,
    #[serde(default, rename = "hydrated")]
    pub hydration: Hydration,
    #[serde(default)]
    pub labels: BTreeMap<String, String>,
    #[serde(rename = "type")]
    pub size: Option<MachineSize>,
    #[serde(rename = "archiveAfter")]
    pub auto_stop_at: Option<Timestamp>,
    pub created_at: Option<Timestamp>,
    pub error: Option<String>,
    pub health: Option<Health>,
    pub health_reason: Option<String>,
}

impl Sandbox {
    #[must_use]
    pub fn gone(id: String) -> Self { Self { id, ..Self::default() } }

    #[must_use]
    pub fn is_degraded(&self) -> bool { self.health == Some(Health::Degraded) }

    #[must_use]
    pub fn condition(&self) -> impl fmt::Display {
        fmt::from_fn(move |formatter| {
            write!(formatter, "{} state {}, health {}", self.id, self.state, self.health.unwrap_or(Health::Unknown))?;
            self.health_reason.as_ref().map_or(Ok(()), |reason| write!(formatter, " ({reason})"))
        })
    }
}

#[derive(Debug, Clone, Copy, Default, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct EnvironmentChoice<'input> {
    #[serde(skip_serializing_if = "Option::is_none")]
    environment: Option<&'input str>,
    no_env: bool,
}

impl<'input> From<Option<&'input str>> for EnvironmentChoice<'input> {
    fn from(value: Option<&'input str>) -> Self { Self { environment: value, no_env: value.is_none() } }
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct CreateSandbox<'input> {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub name: Option<&'input str>,
    #[serde(rename = "type")]
    pub size: MachineSize,
    pub ttl_seconds: Option<u64>,
    pub labels: BTreeMap<&'input str, &'input str>,
    #[serde(flatten)]
    pub environment: EnvironmentChoice<'input>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub from: Option<&'input str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub setup_script: Option<&'input str>,
    pub snapshots: bool,
    pub fail_fast: bool,
}

impl Default for CreateSandbox<'_> {
    fn default() -> Self {
        Self {
            name: None,
            size: MachineSize::Default,
            ttl_seconds: Some(3600),
            labels: BTreeMap::new(),
            environment: EnvironmentChoice::default(),
            from: None,
            setup_script: None,
            snapshots: true,
            fail_fast: false,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum DeletionStatus {
    Pending,
    Processing,
    Blocked,
    Completed,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Deletion {
    #[serde(alias = "id")]
    pub operation_id: String,
    pub status: DeletionStatus,
}
