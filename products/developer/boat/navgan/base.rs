use core::time::Duration;

use gix_hash::ObjectId;
use itertools::Itertools as _;
use jiff::Timestamp;
use rasm_boat::snapshots::{SavedSnapshot, SnapshotStatus};
use rasm_boat::{Client, ProviderError};
use rasm_worktrees::{GitError, TreeChanges};
use serde::{Deserialize, Serialize};
use serde_with::{DisplayFromStr, serde_as};

use crate::config;
use crate::project::{DEFINITION, Definition, Workspace};
use crate::runner::{REMOTE_HOME, REMOTE_STATE_DIR};
use crate::state::{BasePin, Member, Role};
use crate::sync::MirrorState;

// --- [VALUES] --------------------------------------------------------------------------

const SAVED_EVERY: Duration = Duration::from_mins(20);

// --- [TYPES] ---------------------------------------------------------------------------

#[serde_as]
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct BaseRecord {
    pub(crate) snapshot: String,
    #[serde_as(as = "DisplayFromStr")]
    pub(crate) commit: ObjectId,
    #[serde(flatten)]
    pub(crate) sync: MirrorState,
    pub(crate) built_at: u64,
    pub(crate) builder_id: String,
    pub(crate) artifact: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) recipe: Option<Recipe>,
}

#[serde_as]
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Recipe {
    pub(crate) digest: String,
    #[serde_as(as = "DisplayFromStr")]
    pub(crate) head: ObjectId,
}

impl Recipe {
    pub(crate) fn is_due(&self, saved: Option<&SavedSnapshot>, held: Option<&Self>, failed: Option<Timestamp>, max_age: Duration, now: Timestamp) -> bool {
        let since = |at: Timestamp| now.duration_since(at.min(now)).unsigned_abs();
        let stale = match saved.map(|saved| (saved.status, saved.artifact.as_ref().and(saved.saved_at))) {
            None | Some((SnapshotStatus::Ready | SnapshotStatus::Failed, None)) => true,
            Some((SnapshotStatus::Saving, _)) => false,
            Some((SnapshotStatus::Ready | SnapshotStatus::Failed, Some(at))) => since(at) >= max_age || (since(at) >= SAVED_EVERY && held.is_some_and(|held| held.digest != self.digest)),
        };
        stale && failed.is_none_or(|at| since(at) >= SAVED_EVERY)
    }
}

impl BaseRecord {
    pub(crate) fn of(held: Option<Self>, client: &Client, saved: &SavedSnapshot) -> Result<Option<Self>, ProviderError> {
        match (held.filter(|record| record.artifact.is_some() && record.artifact == saved.artifact), &saved.artifact) {
            (None, Some(artifact)) => {
                let path = record_path();
                let relative = path.strip_prefix(REMOTE_HOME).unwrap_or(&path).trim_start_matches('/');
                Ok(client.snapshot_json(artifact, relative)?.map(|record| Self { artifact: Some(artifact.clone()), ..record }))
            }
            (held, _) => Ok(held),
        }
    }

    pub(crate) fn stale_reasons(&self, workspace: &Workspace, settings: &config::Base, now: u64) -> Result<Vec<String>, GitError> {
        let age = Duration::from_millis(now.saturating_sub(self.built_at));
        let held = workspace.worktree.has_commit(self.commit)?;
        let delta = held.then(|| workspace.worktree.changes(Some(self.commit), workspace.head()?, Some(&settings.stale_inputs))).transpose()?;
        let changed = delta.iter().flat_map(TreeChanges::paths).map(String::from_utf8_lossy).join(", ");
        Ok([
            (!changed.is_empty()).then(|| format!("{changed} changed since the base")),
            (!held).then(|| "this repository does not have the base commit".to_owned()),
            (age >= max_age(settings)).then(|| format!("{} hours old", age.as_secs() / 3600)),
        ]
        .into_iter()
        .flatten()
        .collect())
    }

    pub(crate) fn definition_warning(&self, workspace: &Workspace, project: &Definition) -> Result<Option<String>, GitError> {
        let worktree = &workspace.worktree;
        let ahead = |saved: &Recipe| {
            let changed = worktree.has_commit(self.commit)? && project.base_digest(worktree, self.commit)? != saved.digest;
            changed.then(|| Ok::<_, GitError>(worktree.repo.to_thread_local().ahead_behind_counts(self.commit, workspace.head()?)?.ahead)).transpose()
        };
        let distance = self.recipe.as_ref().map_or(Ok(None), ahead)?;
        Ok(distance.filter(|&count| count > 0).map(|count| {
            let commit = self.commit.to_hex_with_len(12);
            format!("this checkout is {count} behind commit {commit}, where the base {} was saved, and its {DEFINITION} states other steps than that base holds", self.snapshot)
        }))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn max_age(settings: &config::Base) -> Duration { settings.max_age_hours.map_or(Duration::from_hours(7 * 24), Duration::from_hours) }

pub(crate) fn record_path() -> String { format!("{REMOTE_STATE_DIR}/base.json") }

pub(crate) fn member_warning(member: &Member, current: Option<&str>) -> Option<String> {
    let current = current.filter(|_| member.id.is_some() && member.role == Role::Pool)?;
    match &member.recovery.base_pin {
        Some(BasePin::Named(name)) if name == current => None,
        Some(BasePin::Named(_)) => Some("member uses another base"),
        Some(BasePin::Blank) => Some("member was created without a base"),
        None => Some("member's base is unknown"),
    }
    .map(str::to_owned)
}
