use core::iter;
use core::time::Duration;
use std::io::Write as _;
use std::process;

use fs_err::OpenOptions;
use gix_hash::ObjectId;
use itertools::Itertools as _;
use jiff::Timestamp;
use rasm_boat::{Sandbox, SandboxState};
use rasm_worktrees::GitError;
use serde::Serialize;

use super::build::build;
use crate::base::{BaseRecord, Recipe, max_age};
use crate::cli::Task;
use crate::errors::{AppError, Failure};
use crate::pool::lease::detach;
use crate::pool::{LABEL_ROLE, LABEL_SNAPSHOT, Pool, PoolError, stale_start, supply};
use crate::runs::rfc3339;
use crate::state::{ProjectState, Refresh, Role};
use crate::sync::DEFAULT_BRANCHES;
use crate::transport::TransferError;
use crate::{Context, output, system};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Default, Serialize)]
pub(in crate::commands) struct Progress {
    refreshing: bool,
    last_refresh_error: Option<String>,
    refresh_detail: Option<String>,
}

impl Progress {
    pub(super) fn of(held: &ProjectState) -> Self {
        match &held.refresh {
            None => Self::default(),
            Some(Refresh::Running { pid, at }) if system::liveness()(*pid, *at) => Self { refreshing: true, ..Self::default() },
            Some(Refresh::Running { at, .. }) => Self::failed("interrupted", "the refresh process exited without reporting a result", *at, system::now_ms()),
            Some(Refresh::Failed { code, message, at }) => Self::failed(code, message, *at, system::now_ms()),
        }
    }

    pub(in crate::commands) fn lines(&self) -> impl Iterator<Item = String> {
        iter::chain(self.refreshing.then(|| "refreshing the base in the background".to_owned()), self.refresh_detail.as_ref().map(|detail| format!("last background base refresh failed ({detail})")))
    }

    fn failed(code: &str, message: &str, at: u64, now: u64) -> Self {
        let recent = (Duration::from_millis(now.saturating_sub(at)) < Duration::from_hours(24)).then(|| (code.to_owned(), format!("{} after start: {message}", rfc3339(at))));
        let (last_refresh_error, refresh_detail) = recent.unzip();
        Self { refreshing: false, last_refresh_error, refresh_detail }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn run(ctx: &Context, project: &str) -> Result<u8, AppError> {
    let pool = Pool::open(ctx)?;
    let lock = (pool.project.name == project).then(|| pool.store.try_lock(&super::lock_name(project))).transpose()?.flatten();
    let stale = lock.as_ref().map(|_| due(&pool, &pool.store.load()?, system::now_ms())).transpose()?.flatten();
    stale.map_or(Ok(0), |recipe| {
        let record = |refresh| pool.store.update(|pool| pool.refresh = refresh);
        record(Some(Refresh::Running { pid: process::id(), at: system::now_ms() }))?;
        let built = logged(&pool, recipe);
        let failure = built.as_ref().err().filter(|error| !matches!(error.cause.as_ref(), Failure::Pool(PoolError::StartsSpent { .. })));
        record(failure.map(|error| Refresh::Failed { code: error.code.to_owned(), message: error.message.clone(), at: system::now_ms() }))?;
        built.map(|()| 0)
    })
}

pub(in crate::commands) fn start(pool: &Pool<'_>) -> Result<(), AppError> {
    let state = pool.store.load()?;
    let now = system::now_ms();
    let active = state.requesting(&pool.requirements, now) > 0 || supply::active(&state, &pool.project, now).contains(pool.workspace.key().as_str());
    (active && due(pool, &state, now)?.is_some()).then(|| detach(Task::Base { project: pool.project.name.clone() }));
    Ok(())
}

fn due(pool: &Pool<'_>, state: &ProjectState, now: u64) -> Result<Option<Recipe>, AppError> {
    let worktree = &pool.workspace.worktree;
    let config = &pool.project.config;
    let compatible = config.sandbox.environment.is_none() || config.base.environment.is_some();
    let candidate = pool
        .project
        .remote
        .as_ref()
        .filter(|_| compatible && config.uses_base() && !state.has_no_start(now))
        .map(|remote| worktree.default_branch_tip(remote, DEFAULT_BRANCHES))
        .transpose()?
        .flatten();
    candidate.map_or(Ok(None), |head| (head == pool.workspace.head()? && worktree.tracked_matches(head)?).then(|| due_at_head(pool, head)).transpose().map(Option::flatten))
}

fn due_at_head(pool: &Pool<'_>, head: ObjectId) -> Result<Option<Recipe>, AppError> {
    let worktree = &pool.workspace.worktree;
    let name = pool.project.base.as_str();
    let wanted = Recipe { digest: pool.project.base_digest(worktree, head)?, head };
    let saved = pool.provider.saved_snapshot(name)?;
    let ProjectState { base: built, refresh, .. } = pool.store.load()?;
    let current_base = saved.as_ref().map(|saved| BaseRecord::of(built.clone(), &pool.provider, saved)).transpose()?.flatten();
    (current_base != built).then(|| pool.store.update(|project| project.base.clone_from(&current_base))).transpose()?;
    let recipe = current_base.as_ref().and_then(|record| record.recipe.as_ref());
    let commits = [current_base.as_ref().map(|record| record.commit), recipe.map(|recipe| recipe.head)];
    let repo = worktree.repo.to_thread_local();
    let later = commits
        .into_iter()
        .flatten()
        .unique()
        .filter(|&stored| stored != head)
        .map(|stored| Ok::<_, GitError>(!worktree.has_commit(stored)? || repo.is_ancestor(head, stored)?))
        .process_results(|mut results| results.any(core::convert::identity))?;
    let failed = match refresh {
        Some(Refresh::Failed { at, .. }) => Timestamp::from_millisecond(at.cast_signed()).ok(),
        Some(Refresh::Running { .. }) | None => None,
    };
    match (!later && wanted.is_due(saved.as_ref(), recipe, failed, max_age(&pool.project.config.base), Timestamp::now())).then(|| active_builder(pool, name)).transpose()? {
        Some(None) => Ok(Some(wanted)),
        Some(Some(builder)) => {
            output::note(format_args!("{} builds a base now, so {name} waits for the next look", builder.name.as_deref().unwrap_or(&builder.id)));
            Ok(None)
        }
        None => Ok(None),
    }
}

fn active_builder(pool: &Pool<'_>, name: &str) -> Result<Option<Sandbox>, rasm_boat::ProviderError> {
    let in_progress = |sandbox: &Sandbox, now| match sandbox.state {
        SandboxState::Running => true,
        SandboxState::Starting => !stale_start(sandbox, now),
        SandboxState::Stopping | SandboxState::Stopped | SandboxState::Error | SandboxState::Cancelled => false,
    };
    let now = system::now_ms();
    pool.provider
        .sandboxes([(LABEL_ROLE, Role::Builder.into_str()), (LABEL_SNAPSHOT, name)], None)
        .filter_ok(Sandbox::owned)
        .process_results(|mut sandboxes| sandboxes.find(|sandbox| in_progress(sandbox, now)))
}

fn logged(pool: &Pool<'_>, recipe: Recipe) -> Result<(), AppError> {
    let path = pool.paths.state.join(format!("base-refresh-{}.log", pool.project.name));
    let mut log = OpenOptions::new().append(true).create(true).open(path).map_err(TransferError::io("opening the base refresh log"))?;
    let mut write = |line: String| writeln!(log, "{} {line}", rfc3339(system::now_ms())).map_err(TransferError::io("writing the base refresh log"));
    write(format!("building the base from {}", recipe.head))?;
    let built = build(pool, &crate::signals::install()?, recipe);
    write(built.as_ref().map_or_else(|error| format!("failed ({})", error.code), |record| format!("saved {}", record.snapshot)))?;
    built.map(drop)
}
