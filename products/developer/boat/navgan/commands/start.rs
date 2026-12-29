use serde::Serialize;

use super::CommandError;
use super::serve::unavailable;
use super::status::{MemberStatus, stop_deadline};
use crate::Context;
use crate::errors::AppError;
use crate::output::{self, Named};
use crate::pool::{Pool, Taken, Want};
use crate::runs::Started;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Serialize)]
struct Report<'taken> {
    project: &'taken str,
    workspace: &'taken str,
    member: StartedSandbox<'taken>,
}

#[derive(Serialize)]
struct StartedSandbox<'taken> {
    #[serde(flatten)]
    status: MemberStatus<'taken>,
    acquired: &'static str,
    #[serde(flatten)]
    start: Started,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn run(ctx: &Context) -> Result<u8, AppError> {
    let pool = Pool::open(ctx)?;
    let key = pool.workspace.key();
    let mut taken = Taken::acquire(&pool, Want::Own, None)?;
    taken.renewed();
    let Taken { member, acquired, target, .. } = taken;
    let sandbox = pool.provider.require(&target.alias)?;
    unavailable(&sandbox).map_or(Ok(()), |state| Err(CommandError::SandboxStopped { id: sandbox.id.clone(), state }))?;
    let row = StartedSandbox { status: MemberStatus::of(&ctx.paths, &member, Some(&sandbox), None, &key), acquired, start: member.start.as_ref().map_or_default(Started::from) };
    ctx.out.report(Report { project: &pool.project.name, workspace: &key, member: row }, || {
        output::text(format_args!("{} is ready ({acquired}); auto-stop {}", Named::from(&member), stop_deadline(sandbox.auto_stop_at)));
    });
    Ok(0)
}
