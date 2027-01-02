use jiff::Timestamp;
use serde::Deserialize;
use tokio::time::Instant;

use crate::errors::BusyReason;
use crate::{ErrorKind, ProviderError, SandboxClient, Wait};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum SnapshotStatus {
    Saving,
    Ready,
    Failed,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SavedSnapshot {
    pub name: String,
    pub status: SnapshotStatus,
    pub error: Option<String>,
    #[serde(rename = "sourceSandboxId")]
    pub source_id: Option<String>,
    #[serde(rename = "noEnv")]
    pub omit_credentials: Option<bool>,
    pub saved_at: Option<Timestamp>,
    #[serde(rename = "snapshotId")]
    pub artifact: Option<String>,
    pub size_bytes: Option<u64>,
}

impl SavedSnapshot {
    pub const MAX_NAME_LENGTH: usize = 63;

    pub fn save<E>(sandbox: &SandboxClient, name: &str, exact: bool, wait: Wait, mut active: impl FnMut() -> Result<(), E>) -> Result<Option<String>, E>
    where E: From<ProviderError> {
        let started = Instant::now();
        let read = |()| sandbox.client.saved_snapshot(name);
        let baseline = wait.until(|budget| {
            let snapshot = budget.retry_while(&mut active, read, ProviderError::is_transient)?;
            Ok::<_, E>(snapshot.as_ref().is_none_or(|saved| saved.status != SnapshotStatus::Saving).then_some(snapshot))
        })?;
        let rejected = |error: &ProviderError| [ErrorKind::RequestRateLimited, ErrorKind::Busy { reason: BusyReason::SaveInProgress }].contains(error.kind());
        let save = |previous: Option<Self>| {
            let send = |()| match sandbox.client.save_snapshot(&sandbox.id, name, exact) {
                Ok(_) => Ok(None),
                Err(error) if error.is_indeterminate() => Ok(Some(error)),
                Err(error) => Err(error),
            };
            let uncertain = wait.remaining(started).retry_while(&mut active, send, rejected)?;
            let current = |snapshot: &Self| snapshot.source_id.as_ref() == Some(&sandbox.id) && (uncertain.is_none() || previous.as_ref() != Some(snapshot));
            let result = wait.remaining(started).until(|remaining| {
                let observed = remaining.retry_while(&mut active, read, ProviderError::is_transient)?.filter(current);
                observed.map_or(Ok(None), |snapshot| snapshot.completion(previous.as_ref())).map_err(E::from)
            })?;
            match (result, uncertain) {
                (None, Some(error)) => Err(error.into()),
                (artifact, _) => Ok::<_, E>(artifact),
            }
        };
        baseline.filter(|_| !wait.remaining(started).timeout.is_zero()).map_or(Ok(None), save)
    }

    fn completion(self, previous: Option<&Self>) -> Result<Option<String>, ProviderError> {
        match self.status {
            SnapshotStatus::Saving => Ok(None),
            SnapshotStatus::Failed => Err(ErrorKind::SaveFailed { name: self.name, message: self.error }.into()),
            SnapshotStatus::Ready => Ok(self.artifact.filter(|id| previous.is_none_or(|old| old.artifact.as_ref() != Some(id) || self.saved_at > old.saved_at))),
        }
    }
}
