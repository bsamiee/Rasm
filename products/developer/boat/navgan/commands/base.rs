use rasm_worktrees::GitError;
use refresh::Progress;
use serde::Serialize;

use super::CommandError;
use crate::errors::AppError;
use crate::output::{self, Named};
use crate::pool::{Pool, check_idle, wait};
use crate::project::{Definition, Workspace};
use crate::runs::{Removal, rfc3339};
use crate::state::ProjectState;
use crate::{Context, system};

// --- [MODULES] -------------------------------------------------------------------------

mod build;
pub(crate) mod refresh;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Default, Serialize)]
pub(super) struct Summary {
    present: bool,
    stale: Option<bool>,
    reasons: Vec<String>,
    pub(super) definition_warning: Option<String>,
    #[serde(flatten)]
    saved: Option<Saved>,
    #[serde(flatten)]
    pub(super) refresh: Progress,
}

#[derive(Serialize)]
struct Saved {
    snapshot: String,
    commit: String,
    built_at: String,
}

#[derive(Serialize)]
struct RemovalReport<'pool> {
    project: &'pool str,
    #[serde(rename = "snapshots_deleted")]
    snapshots: &'pool [&'pool str],
    record_removed: bool,
    #[serde(rename = "builder_deleted")]
    builder: Option<Named<'pool>>,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn remove(ctx: &Context) -> Result<u8, AppError> {
    let pool = Pool::open(ctx)?;
    let project = pool.project.name.as_str();
    let _lock = pool.store.try_lock(&lock_name(project))?.ok_or_else(|| CommandError::BaseBusy { project: project.to_owned() })?;
    let held = pool.store.load()?;
    held.builder().map_or(Ok(()), |builder| check_idle(builder, "remove the base while a build uses"))?;
    let name = pool.project.base.as_str();
    let deleted = wait::retry(|| pool.provider.delete_saved_snapshot(name))?.then_some(name);
    pool.store.update(|state| (state.base, state.base_chosen) = (None, None))?;
    let builder = held.builder();
    builder.map(|builder| pool.fleet().discard(builder, Removal::Builder)).transpose()?;
    let removed = RemovalReport { project, snapshots: deleted.as_slice(), record_removed: held.base.is_some(), builder: builder.map(Named::from) };
    ctx.out.report(removed, || {
        output::text(deleted.map_or_else(|| format!("the provider held no base of {project}"), |gone| format!("deleted the saved snapshot {gone}")));
        builder.into_iter().for_each(|builder| output::text(format_args!("deleted the builder {}", builder.name)));
        output::text("new sandboxes now start blank; existing ones are unchanged");
    });
    Ok(0)
}

pub(super) fn summary(project: &Definition, workspace: &Workspace, held: &ProjectState) -> Result<(Summary, Option<String>), GitError> {
    let (name, config, refresh) = (&project.name, &project.config, Progress::of(held));
    Ok(match &held.base {
        Some(record) => {
            let reasons = record.stale_reasons(workspace, &config.base, system::now_ms())?;
            let definition_warning = record.definition_warning(workspace, project)?;
            let stale = !reasons.is_empty();
            let note =
                (stale && config.uses_base()).then(|| format!("the base {} is stale ({}); the next command of a checkout on the default branch saves it again", record.snapshot, reasons.join("; ")));
            let saved = Saved { snapshot: record.snapshot.clone(), commit: record.commit.to_string(), built_at: rfc3339(record.built_at) };
            (Summary { present: true, stale: Some(stale), reasons, definition_warning, saved: Some(saved), refresh }, note)
        }
        None => {
            let note = config
                .uses_base()
                .then(|| format!("project {name} has no base, so each new sandbox builds its dependencies first; a command in a checkout builds one from a commit the default remote branch holds"));
            (Summary { refresh, ..Summary::default() }, note)
        }
    })
}

fn lock_name(project: &str) -> String { format!("base-{project}") }
