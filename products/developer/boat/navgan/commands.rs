pub(crate) use errors::CommandError;
use rasm_ssh::Target;
use rasm_ssh::forward::Forward;
use serde::Serialize;

use crate::account::Account;
use crate::cli::{Command, Task};
use crate::errors::AppError;
use crate::pool::Pool;
use crate::project::Workspace;
use crate::runner::{Host, SignedUpload, Spec};
use crate::state::{Member, Refusal, Store};
use crate::{Context, account, output, system};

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

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Serialize)]
struct Skipped {
    skipped: &'static str,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

impl Context {
    pub(crate) fn dispatch(&self, command: Command) -> Result<u8, AppError> {
        match command {
            Command::Start => start::run(self),
            Command::Run(args) => run::run(self, &args),
            Command::Serve(args) => serve::run(self, args),
            Command::Fetch(args) => fetch::run(self, &args),
            Command::Status => status::run(self),
            Command::Release => rm::release(self),
            Command::Rm(args) => rm::run(self, &args),
            Command::Helper { task: Task::Base { project } } => base::refresh::run(self, &project),
            Command::Helper { task: Task::Supply { project } } => supply(self, &project),
        }
    }
}

fn active(ctx: &Context) -> Result<Option<(Workspace, Account)>, AppError> {
    let definition = Workspace::defined().map(|workspace| account::load(&ctx.paths).map(|account| (workspace, account))).transpose()?;
    match definition {
        Some((workspace, account)) if account.has_machine() => Ok(Some((workspace, account))),
        missing => {
            ctx.out.report(Skipped { skipped: missing.map_or("no_definition", |_| "no_machine") }, || {});
            Ok(None)
        }
    }
}

impl Pool<'_> {
    fn signed(&self, member: &Member) -> Option<SignedUpload> { member.id.as_ref().map(|id| SignedUpload { provider: self.provider.clone(), sandbox_id: id.clone() }) }

    fn host(&self, target: &Target, member: &Member, spec: Option<Spec>, dedicated: Option<Vec<Forward>>) -> Host {
        Host { target: target.clone(), upload: self.signed(member), spec, dedicated, member: Some(member.name.clone()) }
    }
}

fn supply(ctx: &Context, project: &str) -> Result<u8, AppError> {
    let store = Store::new(&ctx.paths, project);
    let refused = |error: AppError| store.update(|pool| pool.refusal = Some(Refusal { at: system::now_ms(), message: error.to_string() })).err().map_or(error, AppError::from);
    crate::pool::supply::try_lock(&store)?.map(|lock| supplied(ctx, project, lock).map_err(refused)).transpose().map(|_| 0)
}

fn supplied(ctx: &Context, project: &str, alone: std::fs::File) -> Result<(), AppError> {
    let pool = Pool::open(ctx)?;
    match pool.project.name.as_str() {
        name if name == project => {
            env::expected_version(&pool)?;
            base::refresh::start(&pool).unwrap_or_else(|error| output::note(format_args!("warning: could not look at the base: {error}")));
            crate::pool::supply::replenish(&pool, alone)
        }
        _ => Ok(()),
    }
}
