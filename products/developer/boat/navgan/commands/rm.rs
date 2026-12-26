use rasm_boat::Deletion;
use serde::Serialize;

use crate::Context;
use crate::cli::RmArgs;
use crate::errors::AppError;
use crate::output::{self, Named};
use crate::pool::{Pool, check_idle, release_workspace, supply};
use crate::runs::Removal;
use crate::state::Store;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Serialize)]
struct Removed<'pool> {
    project: &'pool str,
    member: Named<'pool>,
    deleted: bool,
    deletion: Option<&'pool Deletion>,
}

#[derive(Serialize)]
struct ReleaseReport<'member> {
    project: &'member str,
    workspace: &'member str,
    released: bool,
    member: Option<Named<'member>>,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn run(ctx: &Context, args: &RmArgs) -> Result<u8, AppError> {
    match args {
        RmArgs { base: true, .. } => super::base::remove(ctx),
        RmArgs { member, .. } => remove(ctx, member.as_deref()),
    }
}

fn remove(ctx: &Context, selected: Option<&str>) -> Result<u8, AppError> {
    let pool = Pool::open(ctx)?;
    let held = pool.resolve(selected)?;
    check_idle(&held, "delete")?;
    let deletion = held.id.as_ref().map(|id| pool.delete(&held.name, id)).transpose()?.flatten();
    pool.forget(&held)?;
    held.id.as_ref().map(|_| pool.removed(&held, Removal::Rm)).transpose()?;
    let member = Named::from(&held);
    ctx.out.report(Removed { project: &pool.project.name, member, deleted: deletion.is_some(), deletion: deletion.as_ref() }, || match deletion {
        Some(_) => output::text(format_args!("deleted {member}")),
        None => output::text(format_args!("dropped the record of {}", held.name)),
    });
    Ok(0)
}

pub(crate) fn release(ctx: &Context) -> Result<u8, AppError> {
    super::active(ctx)?
        .map(|(workspace, account)| {
            let (project, key) = (workspace.load_with(account)?.name, workspace.key());
            let store = Store::new(&ctx.paths, &project);
            let released = store.try_update(|pool| release_workspace(pool, &key))?;
            supply::request(&store, &project);
            let member = released.as_ref().map(Named::from);
            ctx.out.report(ReleaseReport { project: &project, workspace: &key, released: member.is_some(), member }, || match member {
                Some(member) => output::text(format_args!("released {member}; another workspace may use it now")),
                None => output::text(format_args!("this workspace holds no sandbox of project {project}")),
            });
            Ok::<_, AppError>(())
        })
        .transpose()
        .map(|_| 0)
}
