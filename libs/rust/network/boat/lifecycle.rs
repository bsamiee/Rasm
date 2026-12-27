use core::fmt;
use core::num::NonZero;
use std::collections::BTreeMap;

use jiff::Timestamp;
use serde::{Deserialize, Serialize};
use serde_with::base64::Base64;
use serde_with::{serde_as, skip_serializing_none};

use crate::{Client, ProviderError, Wait};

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

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize, strum::Display, strum::IntoStaticStr)]
#[serde(rename_all = "lowercase")]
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
    Error,
    Cancelled,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum SetupState {
    Pending,
    Running,
    Done,
    Failed,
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
    #[serde(rename = "environmentId", skip_serializing_if = "Option::is_none")]
    pub environment_id: Option<String>,
    #[serde(alias = "environment")]
    pub name: Option<String>,
    #[serde(alias = "environmentVersion")]
    pub version: Option<u64>,
    #[serde(alias = "holdsCreatorLogins", skip_serializing_if = "Option::is_none")]
    pub holds_creator_logins: Option<bool>,
}

impl EnvironmentPin {
    #[must_use]
    pub fn matches(&self, name: Option<&str>, version: Option<u64>) -> bool { self.name.as_deref() == name && version.is_none_or(|version| self.version == Some(version)) }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum SandboxAccess {
    Owner,
    Use,
    View,
    #[serde(other)]
    Unknown,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Sandbox {
    pub id: String,
    pub name: Option<String>,
    pub state: SandboxState,
    pub access: Option<SandboxAccess>,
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
    #[serde(rename = "setupStatus")]
    pub setup_state: Option<SetupState>,
    pub setup_error: Option<String>,
}

#[derive(Debug)]
pub enum StartOutcome {
    Running(Sandbox),
    Failed(Sandbox),
    Stopped(Sandbox),
    Missing,
    Abandoned,
    TimedOut,
}

impl Sandbox {
    #[must_use]
    pub fn owned(&self) -> bool { self.access.is_none_or(|access| access == SandboxAccess::Owner) }

    #[must_use]
    pub fn is_degraded(&self) -> bool { self.health == Some(Health::Degraded) }

    #[must_use]
    pub fn condition(&self) -> impl fmt::Display {
        fmt::from_fn(move |formatter| {
            write!(formatter, "{} state {}, health {}", self.id, self.state, self.health.unwrap_or(Health::Unknown))?;
            self.health_reason.as_ref().or(self.error.as_ref()).map_or(Ok(()), |reason| write!(formatter, " ({reason})"))
        })
    }

    pub fn wait_for_start<E>(self, client: &Client, wait: Wait, mut continue_waiting: impl FnMut(&str) -> Result<bool, E>) -> Result<StartOutcome, E>
    where E: From<ProviderError> {
        let id = self.id.clone();
        let mut initial = Some(self);
        let mut inspect = || match continue_waiting(&id) {
            Ok(active) => active.then(|| client.get(&id)).transpose().map(Ok),
            Err(error) => Ok(Err(error)),
        };
        wait.until(|remaining| {
            let observed = match initial.take() {
                Some(sandbox) => Some(Some(sandbox)),
                None => remaining.retry(&mut inspect)??,
            };
            Ok(match observed {
                Some(Some(Self { state: SandboxState::Starting, .. })) => None,
                Some(Some(sandbox @ Self { state: SandboxState::Running, .. })) => match sandbox.setup_state {
                    Some(SetupState::Pending | SetupState::Running) => None,
                    Some(SetupState::Failed) => Some(StartOutcome::Failed(sandbox)),
                    Some(SetupState::Done) | None => Some(StartOutcome::Running(sandbox)),
                },
                Some(Some(sandbox @ Self { state: SandboxState::Error | SandboxState::Cancelled, .. })) => Some(StartOutcome::Failed(sandbox)),
                Some(Some(sandbox @ Self { state: SandboxState::Stopping | SandboxState::Stopped, .. })) => Some(StartOutcome::Stopped(sandbox)),
                Some(None) => Some(StartOutcome::Missing),
                None => Some(StartOutcome::Abandoned),
            })
        })
        .map(|outcome| outcome.unwrap_or(StartOutcome::TimedOut))
    }
}

#[serde_as]
#[derive(Debug, Clone, Copy, Serialize)]
#[serde(tag = "encoding", rename_all = "lowercase")]
pub enum InitialFile<'input> {
    Utf8 {
        path: &'input str,
        content: &'input str,
    },
    Base64 {
        path: &'input str,
        #[serde_as(as = "Base64")]
        content: &'input [u8],
    },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(untagged)]
pub enum AutoStop {
    Disabled,
    AfterSeconds(NonZero<u64>),
}

impl From<Option<u64>> for AutoStop {
    fn from(value: Option<u64>) -> Self { value.and_then(NonZero::new).map_or(Self::Disabled, Self::AfterSeconds) }
}

#[skip_serializing_none]
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize)]
pub struct EnvironmentSelection<'input> {
    #[serde(rename = "environment")]
    pub name: Option<&'input str>,
    #[serde(rename = "noEnv")]
    pub omit_credentials: Option<bool>,
}

#[skip_serializing_none]
#[derive(Debug, Clone, Default, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct CreateSandbox<'input> {
    pub name: Option<&'input str>,
    #[serde(rename = "type")]
    pub size: Option<MachineSize>,
    pub ttl_seconds: Option<AutoStop>,
    #[serde(skip_serializing_if = "BTreeMap::is_empty")]
    pub labels: BTreeMap<&'input str, &'input str>,
    #[serde(flatten)]
    pub environment: EnvironmentSelection<'input>,
    pub from: Option<&'input str>,
    pub setup_script: Option<&'input str>,
    pub snapshots: Option<bool>,
    pub fail_fast: Option<bool>,
    pub env: Option<&'input BTreeMap<&'input str, &'input str>>,
    pub files: Option<&'input [InitialFile<'input>]>,
}

#[skip_serializing_none]
#[derive(Debug, Clone, Copy, Default, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct UpdateSandbox<'input> {
    pub name: Option<&'input str>,
    pub labels: Option<&'input BTreeMap<String, String>>,
    pub ttl_seconds: Option<AutoStop>,
    #[serde(skip_serializing_if = "core::ops::Not::not")]
    pub extend_only: bool,
    pub subdomain: Option<&'input str>,
}

impl CreateSandbox<'_> {
    pub const MAX_NAME_LENGTH: usize = 120;
}

#[skip_serializing_none]
#[derive(Debug, Serialize, strum::IntoStaticStr)]
#[serde(untagged, rename_all_fields = "camelCase")]
#[strum(serialize_all = "lowercase")]
pub enum SandboxAction<'input> {
    Stop {
        exact: bool,
        force: bool,
        require_disk_retention: bool,
    },
    Resume {
        fresh_machine: bool,
        fail_fast: bool,
        #[serde(rename = "type")]
        size: Option<MachineSize>,
        ttl_seconds: Option<AutoStop>,
    },
    Fork {
        #[serde(skip)]
        idempotency_key: Option<&'input str>,
        labels: &'input BTreeMap<&'input str, &'input str>,
        fail_fast: bool,
        ttl_seconds: Option<AutoStop>,
    },
}

#[derive(Debug, Deserialize)]
pub struct Transition {
    pub id: String,
    pub status: String,
    pub sandbox: Option<Sandbox>,
    pub operation: Option<StopOperation>,
    pub forced: Option<bool>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum StopStatus {
    Pending,
    Failing,
    Completed,
    Superseded,
    Failed,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct StopOperation {
    pub id: String,
    pub status: StopStatus,
    pub requested_at: Option<Timestamp>,
    pub last_attempt_at: Option<Timestamp>,
    pub ended_at: Option<Timestamp>,
    pub error: Option<String>,
    pub forced: Option<bool>,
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
    #[serde(rename(deserialize = "targetId"), skip_serializing_if = "Option::is_none")]
    pub target_id: Option<String>,
    #[serde(rename(deserialize = "expectedBy"), skip_serializing_if = "Option::is_none")]
    pub expected_by: Option<Timestamp>,
}

impl Deletion {
    pub fn wait(self, client: &Client, policy: Wait) -> Result<Option<Self>, ProviderError> {
        match self {
            finished @ Self { status: DeletionStatus::Completed, .. } => Ok(Some(finished)),
            Self { operation_id, .. } => policy.until(|remaining| {
                let receipt = remaining.retry(|| client.deletion(&operation_id))?;
                Ok((receipt.status == DeletionStatus::Completed).then_some(receipt))
            }),
        }
    }
}
