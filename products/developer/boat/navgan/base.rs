use core::time::Duration;
use std::collections::BTreeSet;
use std::path::Path;

use itertools::Itertools as _;
use jiff::Timestamp;
use rasm_boat::{Provider, ProviderError, SavedSnapshot, SnapshotStatus};
use rasm_worktrees::{GitError, TreeChanges, Worktree, changes, commit, commits_between, default_branch};
use serde::{Deserialize, Serialize};

use crate::config;
use crate::project::{DEFINITION, Definition};
use crate::runner::{REMOTE_HOME, REMOTE_STATE_DIR};
use crate::state::{BasePin, Member, Role};
use crate::sync::{DEFAULT_BRANCHES, DEFAULT_REMOTE, Held};

// --- [VALUES] --------------------------------------------------------------------------

const SAVED_EVERY: Duration = Duration::from_mins(20);

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct BaseRecord {
    pub(crate) snapshot: String,
    pub(crate) commit: String,
    #[serde(flatten)]
    pub(crate) sync: Held,
    pub(crate) built_at: u64,
    pub(crate) builder_id: String,
    pub(crate) artifact: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) recipe: Option<Recipe>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Recipe {
    pub(crate) digest: String,
    pub(crate) head: String,
}

impl Recipe {
    pub(crate) fn is_due(&self, saved: Option<&SavedSnapshot>, held: Option<&Self>, failed: Option<Timestamp>, max_age: Duration, now: Timestamp) -> bool {
        let since = |at: Timestamp| Duration::try_from(now.duration_since(at)).unwrap_or_default();
        let stale = match saved.map(|saved| (saved.status, saved.artifact.as_ref().and(saved.saved_at))) {
            None | Some((SnapshotStatus::Ready | SnapshotStatus::Failed, None)) => true,
            Some((SnapshotStatus::Saving, _)) => false,
            Some((SnapshotStatus::Ready | SnapshotStatus::Failed, Some(at))) => since(at) >= max_age || (since(at) >= SAVED_EVERY && held.is_some_and(|held| held.digest != self.digest)),
        };
        stale && failed.is_none_or(|at| since(at) >= SAVED_EVERY)
    }
}

impl BaseRecord {
    pub(crate) fn of(held: Option<Self>, provider: &Provider, saved: &SavedSnapshot) -> Result<Option<Self>, ProviderError> {
        match (held.filter(|record| record.artifact.is_some() && record.artifact == saved.artifact), &saved.artifact) {
            (None, Some(artifact)) => {
                let path = record_path();
                let file = provider.snapshot_file(artifact, path.trim_start_matches(REMOTE_HOME).trim_start_matches('/'))?;
                file.map(|response| Ok(Self { artifact: Some(artifact.clone()), ..serde_json::from_slice(&response.bytes()?)? })).transpose()
            }
            (held, _) => Ok(held),
        }
    }

    pub(crate) fn stale_reasons(&self, info: &Worktree, settings: &config::Base, now: u64) -> Vec<String> {
        let age = Duration::from_millis(now.saturating_sub(self.built_at));
        let held = commit(&info.root, &self.commit).ok().flatten().is_some();
        let changes = held.then(|| changes(&info.root, &self.commit, &info.head, Some(&settings.stale_inputs)).unwrap_or_default());
        let changed = changes.iter().flat_map(TreeChanges::paths).map(String::from_utf8_lossy).join(", ");
        [
            (!changed.is_empty()).then(|| format!("{changed} changed since the base")),
            (!held).then(|| "this repository does not have the base commit".to_owned()),
            (age >= max_age(settings)).then(|| format!("{} hours old", age.as_secs() / 3600)),
        ]
        .into_iter()
        .flatten()
        .collect()
    }

    pub(crate) fn definition_warning(&self, info: &Worktree, project: &Definition) -> Option<String> {
        let saved = self.recipe.as_ref()?;
        let own = project.base_recipe(&info.root, &self.commit, &info.head).ok()?;
        let behind = || commits_between(&info.root, &info.head, &self.commit).ok().flatten();
        let lacking = (own.digest != saved.digest).then(behind).flatten().filter(|behind| *behind > 0)?;
        Some(format!("this checkout is {lacking} behind commit {:.12}, where the base {} was saved, and its {DEFINITION} states other steps than that base holds", self.commit, self.snapshot))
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

pub(crate) fn default_tip(root: &Path) -> Option<String> { default_branch(root, DEFAULT_REMOTE, DEFAULT_BRANCHES).ok().flatten().map(|(_, commit)| commit) }
