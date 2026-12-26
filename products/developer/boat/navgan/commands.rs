pub(crate) use errors::CommandError;
use rasm_ssh::Target;
use rasm_worktrees::Worktree;
use serde::Serialize;

use crate::account::Account;
use crate::base::default_tip;
use crate::errors::AppError;
use crate::pool::Pool;
use crate::project::Workspace;
use crate::runner::{Host, SignedUpload, Spec};
use crate::signals::Interrupts;
use crate::state::{Member, Refusal, Store};
use crate::{Context, account, output, provider, system};

// --- [MODULES] -------------------------------------------------------------------------

pub(crate) mod base;
mod env;
mod errors;
pub(crate) mod fetch;
mod forward;
pub(crate) mod rm;
pub(crate) mod route;
pub(crate) mod run;
pub(crate) mod serve;
mod session;
mod shards;
pub(crate) mod start;
pub(crate) mod status;
mod sync;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Serialize)]
struct Skipped {
    skipped: &'static str,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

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

fn runner_host(target: &Target, member: &Member, spec: Option<Spec>, dedicated: Option<Vec<String>>) -> Host {
    let upload = member.id.as_ref().and_then(|sandbox_id| Some(SignedUpload { provider: provider::connect().ok()?, sandbox_id: sandbox_id.clone() }));
    Host { target: target.clone(), upload, spec, dedicated, member: Some(member.name.clone()) }
}

pub(crate) fn supply(ctx: &Context, project: &str) -> Result<u8, AppError> {
    let store = Store::new(&ctx.paths, project);
    let refused = |error: AppError| store.update(|pool| pool.refusal = Some(Refusal { at: system::now_ms(), message: error.to_string() })).err().map_or(error, AppError::from);
    crate::pool::supply::try_lock(&store)?.map(|lock| supplied(ctx, project, lock).map_err(refused)).transpose().map(|_| 0)
}

fn supplied(ctx: &Context, project: &str, alone: std::fs::File) -> Result<(), AppError> {
    let pool = Pool::open(ctx)?;
    match pool.project.name.as_str() {
        name if name == project => {
            let root = &pool.workspace.root;
            env::expected_version(&pool)?;
            base::refresh::start(&pool).unwrap_or_else(|error| output::note(format_args!("warning: could not look at the base: {error}")));
            let commit = default_tip(root).map_or_else(|| Worktree::read(root).map(|info| info.head), Ok)?;
            crate::pool::supply::replenish(&pool, alone, &pool.project.step_digests(root, &commit)?, |up| {
                base::prepare(&pool, up, &commit, &Interrupts::install()?).map(|(_, steal, steps)| (steal, steps))
            })
        }
        _ => Ok(()),
    }
}
