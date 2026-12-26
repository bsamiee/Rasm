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
    super::active(ctx)?.map_or(Ok(0), |(workspace, account)| {
        let project = workspace.load_with(account)?;
        let pool = Pool::of(ctx, workspace, project)?;
        let workspace = pool.workspace.key();
        let Taken { member, acquired, target, .. } = pool.acquire(&Want::Own, None)?;
        let sandbox = pool.provider.get(target.alias())?;
        let row = Member { status: MemberStatus::of(&ctx.paths, &member, Some(&sandbox), &workspace), acquired, start: member.start.as_ref().map_or_default(Started::from) };
        ctx.out.report(Report { project: &pool.project.name, workspace: &workspace, member: row }, || {
            let stop = sandbox.auto_stop_at.map_or_else(|| "off".to_owned(), |at| at.to_string());
            output::text(format_args!("{} is ready ({acquired}); auto-stop {stop}", Named::from(&member)));
        });
        Ok(0)
    })
}
