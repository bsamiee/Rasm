use core::time::Duration;
use std::io::{self, Write as _};

use gix_hash::ObjectId;
use rasm_boat::snapshots::SavedSnapshot;
use rasm_worktrees::Snapshot;

use crate::base::{self, BaseRecord, Recipe};
use crate::commands::CommandError;
use crate::errors::AppError;
use crate::pool::{Pool, Provisioned, wait};
use crate::provider::upload_timeout;
use crate::runner::Spec;
use crate::runs::Removal;
use crate::signals::Interrupts;
use crate::state::{Lease, LeaseKind};
use crate::sync::{self, Event, LogSink, MirrorRequest, MirrorState, RunCredentials, RunEnd, RunInput, RunMode};
use crate::transport::TransferError;
use crate::{SERVICE, output, system};

// --- [VALUES] --------------------------------------------------------------------------

const SAVE_LIMIT: Duration = Duration::from_hours(1);

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn build(pool: &Pool<'_>, interrupts: &Interrupts, recipe: Recipe) -> Result<BaseRecord, AppError> {
    output::note(format_args!("building the base of {} from {}", pool.project.name, recipe.head));
    let up = pool.builder(&Lease::new(LeaseKind::Session, "base build"))?;
    let built = prepare(pool, &up, recipe.head, interrupts).and_then(|sync| saved(pool, &up, sync, recipe, interrupts));
    let cleaned = pool.release().and_then(|()| pool.discard(&up.member, Removal::Builder));
    built.and_then(|record| cleaned.map(|_| record).map_err(AppError::from))
}

fn prepare(pool: &Pool<'_>, up: &Provisioned, commit: ObjectId, interrupts: &Interrupts) -> Result<MirrorState, AppError> {
    let project = &pool.project;
    output::note("running the setup and ensure steps and [base] warm on the builder");
    let command = project.config.base.warm.as_deref().unwrap_or("true");
    let snapshot = Snapshot::capture(&pool.workspace.worktree, SERVICE, Some(commit))?;
    let credentials = RunCredentials::gather(snapshot.worktree, &project.config.run, Vec::new());
    let request = MirrorRequest { project: &project.name, snapshot: &snapshot, history: project.config.sync.history, held: &up.member.sync };
    let spec = Spec::new(project);
    let settle = ["settle".to_owned(), project.name.clone(), format!("spec={}", spec.hash)];
    let host = pool.host(&up.target, &up.member, Some(spec), None);
    let mut stderr = io::stderr();
    let mut log = LogSink(&mut stderr, Vec::new());
    let ran = sync::run_command(&host, &request, &RunInput { command, credentials: &credentials, workspace: None, mode: RunMode::default() }, &mut log, interrupts)?;
    uninterrupted(interrupts)?;
    let finished = match ran.end {
        RunEnd::Done(finished) => Ok(finished),
        RunEnd::Lost { status } => Err(CommandError::BuilderLost { status }),
    }?;
    (finished.exit_code == 0).ok_or_else(|| {
        let failed = log.1.iter().rev().find_map(|event| match event {
            Event::FailedStep(step) => Some(format!("the {step} step")),
            Event::Synced
            | Event::Launching(_)
            | Event::Timing { .. }
            | Event::Step { .. }
            | Event::Started
            | Event::Ready
            | Event::Listening(_)
            | Event::HandBack(_)
            | Event::NoDirectory
            | Event::Reattached
            | Event::Other(_) => None,
        });
        CommandError::PrepareFailed { member: up.member.name.clone(), step: failed.unwrap_or_else(|| command.to_owned()), code: finished.exit_code }
    })?;
    let settled = sync::invoke(&host, &settle, None, Duration::MAX)?;
    stderr.lock().write_all(&settled.stderr).map_err(TransferError::io("writing settle output"))?;
    (settled.status.success() && String::from_utf8_lossy(&settled.stdout).contains("settled")).ok_or(CommandError::Unsettled(settled.status))?;
    Ok(ran.sync)
}

fn saved(pool: &Pool<'_>, up: &Provisioned, sync: MirrorState, recipe: Recipe, interrupts: &Interrupts) -> Result<BaseRecord, AppError> {
    let id = &up.sandbox.id;
    let stated = BaseRecord { snapshot: pool.project.base_name(), commit: recipe.head, sync, built_at: system::now_ms(), builder_id: id.clone(), artifact: None, recipe: Some(recipe) };
    let bytes = serde_json::to_vec(&stated).map_err(|error| TransferError::io("serializing the base record")(error.into()))?;
    let timeout = upload_timeout(bytes.len().saturating_cast());
    let sandbox = pool.provider.sandbox(id);
    sandbox.upload(&base::record_path(), bytes.into(), timeout)?;
    output::note(format_args!("saving {} ({id}) as {}", up.member.name, stated.snapshot));
    let artifact = SavedSnapshot::save(&sandbox, &stated.snapshot, true, wait::policy(SAVE_LIMIT), || uninterrupted(interrupts).map_err(AppError::from))?
        .ok_or_else(|| CommandError::SaveTimeout { snapshot: stated.snapshot.clone(), waited: SAVE_LIMIT })?;
    let record = BaseRecord { artifact: Some(artifact), ..stated };
    pool.store.update(|project| {
        (project.base_chosen, project.base) = (record.artifact.clone(), Some(record.clone()));
    })?;
    Ok(record)
}

fn uninterrupted(interrupts: &Interrupts) -> Result<(), CommandError> { interrupts.exit_status().is_none().ok_or(CommandError::Interrupted) }
