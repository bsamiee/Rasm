use serde::Serialize;

use super::CommandError;
use super::serve::unavailable;
use super::status::MemberStatus;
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
    member: Member<'taken>,
}

#[derive(Serialize)]
struct Member<'taken> {
    #[serde(flatten)]
    status: MemberStatus<'taken>,
    acquired: &'static str,
    #[serde(flatten)]
    start: Started,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn run(ctx: &Context) -> Result<u8, AppError> {
    super::active(ctx)?.map_or(Ok(0), |(workspace, account)| {
        let project = workspace.load_with(account)?;
        let pool = Pool::of(ctx, workspace, project)?;
        let key = pool.workspace.key();
        let mut taken = pool.acquire(&Want::Own, None)?;
        taken.renewed();
        let Taken { member, acquired, target, .. } = taken;
        let sandbox = pool.provider.require(target.alias())?;
        unavailable(&sandbox).map_or(Ok(()), |state| Err(CommandError::SandboxStopped { id: sandbox.id.clone(), state }))?;
        let row = Member { status: MemberStatus::of(&ctx.paths, &member, Some(&sandbox), &key), acquired, start: member.start.as_ref().map_or_default(Started::from) };
        ctx.out.report(Report { project: &pool.project.name, workspace: &key, member: row }, || {
            let stop = sandbox.auto_stop_at.map_or_else(|| "off".to_owned(), |at| at.to_string());
            output::text(format_args!("{} is ready ({acquired}); auto-stop {stop}", Named::from(&member)));
        });
        Ok(0)
    })
}
