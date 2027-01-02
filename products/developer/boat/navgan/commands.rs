use rustix::process;

use crate::cli::{Command, Task};
use crate::errors::AppError;
use crate::pool::Pool;
use crate::project::Workspace;
use crate::state::{Refusal, Store};
use crate::{Context, output, system};

// --- [MODULES] -------------------------------------------------------------------------

mod base;
mod env;
mod errors;
mod fetch;
mod forward;
mod rm;
pub(crate) mod route;
mod run;
mod serve;
mod session;
mod shards;
mod start;
mod status;
mod sync;

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn dispatch(ctx: &Context, command: Command) -> Result<u8, AppError> {
    match command {
        Command::Start => start::run(ctx),
        Command::Run(args) => route::explicit(ctx, args),
        Command::Serve(args) => serve::run(ctx, args),
        Command::Fetch(args) => fetch::run(ctx, &args),
        Command::Status => status::run(ctx),
        Command::Release => rm::release(ctx),
        Command::Rm(args) => rm::run(ctx, &args),
        Command::Helper { task } => {
            (process::getpid() != process::getpgrp()).then(process::setsid).transpose().map_err(std::io::Error::from).map_err(crate::transport::TransferError::io("detaching a helper"))?;
            let name = task.into_str();
            match task {
                Task::Base { project } => base::refresh::run(ctx, &project),
                Task::Supply { project, revision } => supply(ctx, name, &project, revision.as_deref()),
                Task::Prune { project, ids } => rm::prune(ctx, &project, &ids),
            }
        }
    }
}

fn supply(ctx: &Context, name: &str, project: &str, revision: Option<&str>) -> Result<u8, AppError> {
    let store = Store::new(&ctx.paths, project);
    let refused = |error: AppError, requirements| {
        let refusal = Refusal { at: system::now_ms(), message: error.message.clone(), requirements };
        store.update(|pool| pool.refusal = Some(refusal)).err().map_or(error, AppError::from)
    };
    let run = |lock| {
        let (workspace, definition) = Workspace::open(&ctx.paths, revision).map_err(|error| refused(error, None))?;
        (definition.name == project)
            .then(|| {
                let pool = Pool::of(ctx, workspace, definition).map_err(|error| refused(error, None))?;
                supplied(&pool, lock).map_err(|error| refused(error, Some(pool.requirements)))
            })
            .transpose()
            .map(drop)
    };
    store.try_lock(name)?.map(run).transpose().map(|_| 0)
}

fn supplied(pool: &Pool<'_>, alone: std::fs::File) -> Result<(), AppError> {
    env::expected_version(pool)?;
    pool.workspace.commit.is_none().then(|| base::refresh::start(pool)).transpose().map_or_else(|error| output::note(format_args!("warning: could not look at the base: {error}")), drop);
    crate::pool::supply::replenish(pool, alone)
}

// --- [EXPORTS] -------------------------------------------------------------------------

pub(crate) use errors::CommandError;
