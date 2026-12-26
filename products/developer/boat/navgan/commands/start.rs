use serde::Serialize;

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
    let Some((workspace, account)) = super::active(ctx)? else { return Ok(0) };
    let project = workspace.load_with(account)?;
    let pool = Pool::of(ctx, workspace, project)?;
    let workspace = pool.workspace.key();
    let Taken { member, acquired, .. } = pool.acquire(&Want::Own, None)?;
    let sandbox = pool.provider.get(member.id.as_deref().unwrap_or_default())?;
    let row = Member { status: MemberStatus::of(&ctx.paths, &member, Some(&sandbox), &workspace), acquired, start: member.start.as_ref().map_or_default(Started::from) };
    ctx.out.report(Report { project: &pool.project.name, workspace: &workspace, member: row }, || {
        output::text(format_args!("{} is ready ({acquired}); auto-stop {}", Named::from(&member), sandbox.auto_stop_at.as_deref().unwrap_or("off")));
    });
    Ok(0)
}
