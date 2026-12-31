use core::fmt;

use jiff::Timestamp;
use serde::{Deserialize, Serialize};

use crate::ProviderError;
use crate::lifecycle::MachineSize;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [LIMITS]

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, strum::Display)]
#[serde(rename_all = "lowercase")]
#[strum(serialize_all = "lowercase")]
pub enum StartWindow {
    Minute,
    Hour,
    Day,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct WindowUsage {
    pub limit: u64,
    pub used: u64,
    pub remaining: u64,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct StartUsage {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub unlimited: Option<bool>,
    pub minute: Option<WindowUsage>,
    pub hour: Option<WindowUsage>,
    pub day: Option<WindowUsage>,
}

impl StartUsage {
    #[must_use]
    pub const fn is_unlimited(self) -> bool { matches!(self.unlimited, Some(true)) }

    pub fn windows(self) -> impl Iterator<Item = (StartWindow, WindowUsage)> {
        [(StartWindow::Minute, self.minute), (StartWindow::Hour, self.hour), (StartWindow::Day, self.day)].into_iter().filter_map(|(window, usage)| Some((window, usage?)))
    }
}

#[derive(Debug, Clone, PartialEq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Limits {
    pub active_sandboxes: u64,
    pub max_active_sandboxes: u64,

    pub starts: Option<StartUsage>,
    pub next_start_dollars: Option<f64>,
    pub can_start: Option<bool>,
    pub start_blocked_reason: Option<String>,
    pub billing_status: Option<String>,

    #[serde(default)]
    pub machine_types: Vec<MachineAvailability>,
    #[serde(default)]
    pub features: Vec<FeatureAvailability>,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
pub struct MachineAvailability {
    #[serde(rename = "type")]
    pub size: MachineSize,
    pub available: bool,
    pub reason: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct FeatureAvailability {
    pub key: String,
    pub label: String,
    pub min_plan_dollars: u64,
    pub new_account_min_plan_dollars: u64,
    pub available: bool,
    pub kept: bool,
}

// --- [ENVIRONMENTS]

#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Environment {
    pub id: String,
    pub name: String,
    #[serde(default)]
    pub is_default: bool,
    #[serde(rename = "latestVersionNumber")]
    pub version: Option<u64>,
    #[serde(default)]
    pub versions: Vec<EnvironmentVersion>,
}

impl Environment {
    #[must_use]
    pub fn latest_version(&self) -> u64 { self.version.unwrap_or_else(|| self.versions.iter().map(|version| version.number).max().unwrap_or_default()) }
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct EnvironmentVersion {
    pub id: String,
    #[serde(rename = "versionNumber")]
    pub number: u64,
    pub sandbox_count: u64,
    pub created_at: Timestamp,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct EnvironmentUpgrade {
    pub success: bool,
    pub upgraded: u64,
    pub upgraded_live: Option<u64>,
    pub upgraded_stopped: Option<u64>,
    pub failed: u64,
    #[serde(default)]
    pub failures: Vec<EnvironmentUpgradeFailure>,
    pub latest_version_id: Option<String>,
}

impl EnvironmentUpgrade {
    pub fn confirmed(self) -> Result<Self, ProviderError> {
        match self {
            Self { success: true, failed: 0, .. } => Ok(self),
            failed => Err(ProviderError::UpgradeRefused(Box::new(failed))),
        }
    }
}

impl fmt::Display for EnvironmentUpgrade {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{} upgraded", self.upgraded)?;
        (self.failed > 0).then(|| write!(f, ", {} failed", self.failed)).transpose()?;
        self.failures.iter().try_for_each(|failure| write!(f, ", {} ({})", failure.sandbox_id.as_deref().unwrap_or("sandbox"), failure.message.as_deref().unwrap_or(&failure.code)))
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct EnvironmentUpgradeFailure {
    pub sandbox_id: Option<String>,
    #[serde(rename = "error")]
    pub code: String,
    pub message: Option<String>,
}
