use core::time::Duration;
use std::fs::OpenOptions;
use std::io::Write as _;
use std::process;

use jiff::{SignedDuration, Timestamp};
use rasm_boat::{Sandbox, SandboxState};
use rasm_worktrees::{GitError, Worktree, commit, is_ancestor, tracked_matches};
use serde::Serialize;

use super::build::build;
use crate::base::{BaseRecord, Recipe, default_tip, max_age};
use crate::errors::{AppError, Failure};
use crate::pool::lease::detach;
use crate::pool::{LABEL_ROLE, Pool, PoolError, START_LIMIT};
use crate::runs::rfc3339;
use crate::signals::Interrupts;
use crate::state::{ProjectState, Refresh, Role};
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
            Some(Refresh::Running { pid, at }) if system::runs_since(*pid, *at) => Self { refreshing: true, ..Self::default() },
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
        self.refreshing
            .then(|| "refreshing the base in the background".to_owned())
            .into_iter()
            .chain(self.refresh_detail.as_ref().map(|detail| format!("last background base refresh failed ({detail})")))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(in crate::commands) fn start(pool: &Pool<'_>) -> Result<(), AppError> {
    due(pool)?.into_iter().for_each(|_| detach(&["base", &pool.project.name]));
    Ok(())
}

fn due(pool: &Pool<'_>) -> Result<Option<(String, Recipe)>, AppError> {
    (!pool.store.load()?.has_no_start(system::now_ms()))
        .then(|| {
            let info = Worktree::read(&pool.workspace.root)?;
            let current = default_tip(&info.root).filter(|tip| *tip == info.head).map(|_| tracked_matches(&info.root, "HEAD")).transpose()?;
            match current {
                Some(true) => due_at_head(pool, &info).map(|recipe| recipe.map(|recipe| (info.head, recipe))),
                Some(false) | None => Ok(None),
            }
        })
        .transpose()
        .map(Option::flatten)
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
        .map(|stored| Ok(stored != head && (commit(root, stored).ok().flatten().is_none() || is_ancestor(root, head, stored)?)))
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
    let in_progress = |sandbox: &Sandbox, now: Timestamp, limit: SignedDuration| match sandbox.state {
        SandboxState::Running => true,
        SandboxState::Starting => sandbox.created_at.is_none_or(|at| now.duration_since(at) < limit),
        SandboxState::Stopping | SandboxState::Stopped | SandboxState::Error | SandboxState::Gone => false,
    };
    let listed = pool.provider.list(Some((LABEL_ROLE, role)))?;
    let (now, limit) = (Timestamp::now(), START_LIMIT.try_into().unwrap_or_default());
    Ok(listed
        .into_iter()
        .find(|sandbox| sandbox.labels.get(LABEL_ROLE).is_some_and(|label| label == role) && sandbox.name.as_ref().is_some_and(|name| name.starts_with(&prefix)) && in_progress(sandbox, now, limit)))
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
        record(failure.map(|error| Refresh::Failed { code: error.code().to_owned(), message: error.to_string(), at: system::now_ms() }))?;
        built.map(|()| 0)
    })
}

fn logged(pool: &Pool<'_>, commit: &str, recipe: Recipe) -> Result<(), AppError> {
    let path = pool.paths.state.join(format!("base-refresh-{}.log", pool.project.name));
    let mut log = OpenOptions::new().append(true).create(true).open(path).map_err(TransferError::io("opening the base refresh log"))?;
    let mut write = |line: String| writeln!(log, "{} {line}", rfc3339(system::now_ms())).map_err(TransferError::io("writing the base refresh log"));
    write(format!("building the base from {commit}"))?;
    let built = build(pool, &Interrupts::install()?, commit, recipe);
    write(built.as_ref().map_or_else(|error| format!("failed ({})", error.code()), |record| format!("saved {}", record.snapshot)))?;
    built.map(drop)
}
