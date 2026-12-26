use core::cell::OnceCell;
use core::time::Duration;
use std::io::{self, Write as _};

use rasm_boat::{BusyReason, ErrorKind, SnapshotStatus};
use rasm_worktrees::{Snapshot, Worktree};
use tempfile::NamedTempFile;

use crate::base::{self, BaseRecord, Recipe};
use crate::commands::CommandError;
use crate::errors::AppError;
use crate::pool::{Pool, Provisioned, wait};
use crate::provider::upload_timeout;
use crate::runner::Spec;
use crate::runs::Removal;
use crate::signals::Interrupts;
use crate::state::{Lease, LeaseKind};
use crate::sync::{self, Event, Held, LogSink, MirrorRequest, RunCredentials, RunEnd, RunInput, RunMode};
use crate::transport::TransferError;
use crate::{output, system};

// --- [VALUES] --------------------------------------------------------------------------

const SAVE_LIMIT: Duration = Duration::from_hours(1);

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn build(pool: &Pool<'_>, interrupts: &Interrupts, commit: &str, recipe: Recipe) -> Result<BaseRecord, AppError> {
    output::note(format_args!("building the base of {} from {commit}", pool.project.name));
    let up = pool.builder(&Lease::new(LeaseKind::Session, "base build"))?;
    let built = prepare(pool, &up, commit, interrupts).and_then(|sync| saved(pool, &up, sync, commit, recipe, interrupts));
    let cleaned = pool.release().and_then(|()| pool.discard(&up.member, Removal::Builder));
    built.and_then(|record| cleaned.map(|_| record).map_err(AppError::from))
}

fn prepare(pool: &Pool<'_>, up: &Provisioned, commit: &str, interrupts: &Interrupts) -> Result<Held, AppError> {
    let project = &pool.project;
    output::note("running the setup and ensure steps and [base] warm on the builder");
    let command = project.config.base.warm.as_deref().unwrap_or("true");
    let info = Worktree::read(&pool.workspace.root)?.at_commit(commit.to_owned());
    let snapshot = Snapshot::committed(&info)?;
    let credentials = RunCredentials::gather(&info.root, project.run_token_source(), Vec::new());
    let request = MirrorRequest { project: &project.name, info: &info, snapshot: &snapshot, history: project.config.sync.history, held: &up.member.sync };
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
    let (settled, _) = sync::invoke(&host, &settle, &[], Duration::MAX)?;
    stderr.lock().write_all(&settled.stderr).map_err(TransferError::io("writing settle output"))?;
    (settled.status.success() && String::from_utf8_lossy(&settled.stdout).contains("settled")).ok_or(CommandError::Unsettled(settled.status))?;
    Ok(ran.sync)
}

fn saved(pool: &Pool<'_>, up: &Provisioned, sync: Held, commit: &str, recipe: Recipe, interrupts: &Interrupts) -> Result<BaseRecord, AppError> {
    let id = &up.sandbox.id;
    let stated = BaseRecord { snapshot: pool.project.base_name(), commit: commit.to_owned(), sync, built_at: system::now_ms(), builder_id: id.clone(), artifact: None, recipe: Some(recipe) };
    let mut file = NamedTempFile::new_in(&pool.paths.state).map_err(TransferError::io("writing the base's record"))?;
    serde_json::to_writer(&mut file, &stated).map_err(|error| TransferError::io("writing the base's record")(error.into()))?;
    pool.provider.upload_file(id, &base::record_path(), file.path(), upload_timeout)?;
    output::note(format_args!("saving {} ({id}) as {}", up.member.name, stated.snapshot));
    let record = BaseRecord { artifact: save(pool, id, &stated.snapshot, interrupts)?, ..stated };
    pool.store.update(|project| {
        (project.base_chosen, project.base) = (record.artifact.clone(), Some(record.clone()));
    })?;
    Ok(record)
}

fn save(pool: &Pool<'_>, id: &str, name: &str, interrupts: &Interrupts) -> Result<Option<String>, AppError> {
    let provider = &pool.provider;
    let late = || CommandError::SaveTimeout { snapshot: name.to_owned(), waited: SAVE_LIMIT };
    let previous = provider.saved_snapshot(name)?.and_then(|snapshot| snapshot.artifact);
    let announced = OnceCell::new();
    wait::until(SAVE_LIMIT, || match wait::retry(|| provider.save_snapshot(id, name, true)) {
        Err(error) if matches!(error.kind(), ErrorKind::Busy { reason: BusyReason::SaveInProgress }) => {
            let () = *announced.get_or_init(|| output::note(format_args!("another save of {name} is in progress; waiting for it to settle")));
            uninterrupted(interrupts)?;
            Ok::<_, AppError>(None)
        }
        saved => Ok(Some(saved?)),
    })?
    .ok_or_else(late)?;
    wait::until(SAVE_LIMIT, || match wait::retry(|| provider.saved_snapshot(name))? {
        Some(snapshot) if snapshot.status == SnapshotStatus::Failed => Err(CommandError::BaseSaveFailed { snapshot: name.to_owned(), message: snapshot.error }.into()),
        Some(snapshot) if snapshot.saved_from(id, previous.as_deref()) => Ok(Some(snapshot.artifact)),
        _ => Ok::<_, AppError>(None),
    })?
    .ok_or_else(|| late().into())
}

fn uninterrupted(interrupts: &Interrupts) -> Result<(), CommandError> { interrupts.exit_status().is_none().ok_or(CommandError::Interrupted) }
