use core::iter;
use core::time::Duration;
use std::io::Write as _;
use std::process;

use fs_err::OpenOptions;
use jiff::Timestamp;
use rasm_boat::{Sandbox, SandboxState};
use rasm_worktrees::{GitError, Worktree, commit, default_branch, is_ancestor, tracked_matches};
use serde::Serialize;

use super::build::build;
use crate::base::{BaseRecord, Recipe, max_age};
use crate::errors::{AppError, Failure};
use crate::pool::lease::detach;
use crate::pool::{LABEL_ROLE, Pool, PoolError, stale_start, supply};
use crate::runs::rfc3339;
use crate::state::{ProjectState, Refresh, Role};
use crate::sync::{DEFAULT_BRANCHES, DEFAULT_REMOTE};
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

    fn failed(code: &str, message: &str, at: u64, now: u64) -> Self {
        let recent = (Duration::from_millis(now.saturating_sub(at)) < Duration::from_hours(24)).then(|| (code.to_owned(), format!("{} after start: {message}", rfc3339(at))));
        let (last_refresh_error, refresh_detail) = recent.unzip();
        Self { refreshing: false, last_refresh_error, refresh_detail }
    }

    pub(in crate::commands) fn lines(&self) -> impl Iterator<Item = String> {
        iter::chain(self.refreshing.then(|| "refreshing the base in the background".to_owned()), self.refresh_detail.as_ref().map(|detail| format!("last background base refresh failed ({detail})")))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(in crate::commands) fn start(pool: &Pool<'_>) -> Result<(), AppError> {
    let state = pool.store.load()?;
    let now = system::now_ms();
    let active = state.requesting(pool.project.config.sandbox.environment.as_deref(), now) > 0 || supply::active(&state, &pool.project, now).contains(pool.workspace.key().as_str());
    (active && due(pool)?.is_some()).then(|| detach(["base", &pool.project.name]));
    Ok(())
}

fn due(pool: &Pool<'_>) -> Result<Option<(String, Recipe)>, AppError> {
    let info = (!pool.store.load()?.has_no_start(system::now_ms())).then(|| Worktree::read(&pool.workspace.root)).transpose()?;
    match info {
        Some(info) if default_branch(&info.root, DEFAULT_REMOTE, DEFAULT_BRANCHES)?.is_some_and(|(_, tip)| tip == info.head) && tracked_matches(&info.root, "HEAD")? =>
            due_at_head(pool, &info).map(|recipe| recipe.map(|recipe| (info.head, recipe))),
        Some(_) | None => Ok(None),
    }
}

fn due_at_head(pool: &Pool<'_>, info: &Worktree) -> Result<Option<Recipe>, AppError> {
    let Worktree { root, head, .. } = info;
    let (name, wanted) = (pool.project.base_name(), pool.project.base_recipe(root, head, head)?);
    let saved = pool.provider.saved_snapshot(&name)?;
    let ProjectState { base: built, refresh, .. } = pool.store.load()?;
    let held = saved.as_ref().map(|saved| BaseRecord::of(built.clone(), &pool.provider, saved)).transpose()?.flatten();
    (held != built).then(|| pool.store.update(|project| project.base.clone_from(&held))).transpose()?;
    let recipe = held.as_ref().and_then(|record| record.recipe.as_ref());
    let commits = [held.as_ref().map(|record| &record.commit), recipe.map(|recipe| &recipe.head)];
    let later = commits
        .into_iter()
        .flatten()
        .map(|stored| Ok(stored != head && (commit(root, stored)?.is_none() || is_ancestor(root, head, stored)?)))
        .try_fold(false, |later, next: Result<bool, GitError>| next.map(|next| later || next))?;
    let failed = match refresh {
        Some(Refresh::Failed { at, .. }) => Timestamp::from_millisecond(at.cast_signed()).ok(),
        Some(Refresh::Running { .. }) | None => None,
    };
    match (!later && wanted.is_due(saved.as_ref(), recipe, failed, max_age(&pool.project.config.base), Timestamp::now())).then(|| active_builder(pool, &name)).transpose()? {
        Some(None) => Ok(Some(wanted)),
        Some(Some(builder)) => {
            output::note(format_args!("{} builds a base now, so {name} waits for the next look", builder.name.as_deref().unwrap_or(&builder.id)));
            Ok(None)
        }
        None => Ok(None),
    }
}

fn active_builder(pool: &Pool<'_>, name: &str) -> Result<Option<Sandbox>, rasm_boat::ProviderError> {
    let role = Role::Builder.into_str();
    let prefix = format!("{name}-");
    let in_progress = |sandbox: &Sandbox, now| match sandbox.state {
        SandboxState::Running => true,
        SandboxState::Starting => !stale_start(sandbox, now),
        SandboxState::Stopping | SandboxState::Stopped | SandboxState::Error | SandboxState::Gone => false,
    };
    let listed = pool.provider.list(Some((LABEL_ROLE, role)))?;
    let now = system::now_ms();
    Ok(listed.into_iter().find(|sandbox| {
        sandbox.labels.get(LABEL_ROLE).is_some_and(|label| label == role) && sandbox.name.as_ref().is_some_and(|candidate| candidate.starts_with(&prefix)) && in_progress(sandbox, now)
    }))
}

pub(crate) fn run(ctx: &Context, project: &str) -> Result<u8, AppError> {
    let pool = Pool::open(ctx)?;
    let lock = (pool.project.name == project).then(|| pool.store.try_lock(&super::lock_name(project))).transpose()?.flatten();
    let stale = lock.as_ref().map(|_| due(&pool)).transpose()?.flatten();
    stale.map_or(Ok(0), |(commit, recipe)| {
        let record = |refresh| pool.store.update(|pool| pool.refresh = refresh);
        record(Some(Refresh::Running { pid: process::id(), at: system::now_ms() }))?;
        let built = logged(&pool, &commit, recipe);
        let failure = built.as_ref().err().filter(|error| !matches!(error.cause.as_ref(), Failure::Pool(PoolError::StartsSpent { .. })));
        record(failure.map(|error| Refresh::Failed { code: error.code().to_owned(), message: error.message().to_owned(), at: system::now_ms() }))?;
        built.map(|()| 0)
    })
}

fn logged(pool: &Pool<'_>, commit: &str, recipe: Recipe) -> Result<(), AppError> {
    let path = pool.paths.state.join(format!("base-refresh-{}.log", pool.project.name));
    let mut log = OpenOptions::new().append(true).create(true).open(path).map_err(TransferError::io("opening the base refresh log"))?;
    let mut write = |line: String| writeln!(log, "{} {line}", rfc3339(system::now_ms())).map_err(TransferError::io("writing the base refresh log"));
    write(format!("building the base from {commit}"))?;
    let built = build(pool, &crate::signals::install()?, commit, recipe);
    write(built.as_ref().map_or_else(|error| format!("failed ({})", error.code()), |record| format!("saved {}", record.snapshot)))?;
    built.map(drop)
}
