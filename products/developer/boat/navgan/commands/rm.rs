use std::collections::BTreeMap;

use itertools::Itertools as _;
use rasm_boat::lifecycle::Deletion;
use serde::Serialize;

use crate::cli::RmArgs;
use crate::errors::AppError;
use crate::output::{self, Named};
use crate::pool::{Pool, release_workspace, supply};
use crate::project::{Workspace, current_directory};
use crate::runs::Removal;
use crate::state::Store;
use crate::{Context, account};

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
    workspace: &'member str,
    released: bool,
    sandboxes: &'member [Named<'member>],
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn run(ctx: &Context, args: &RmArgs) -> Result<u8, AppError> {
    match args {
        RmArgs { base: true, .. } => super::base::remove(ctx),
        RmArgs { member, .. } => remove(ctx, member.as_deref()),
    }
}

pub(crate) fn release(ctx: &Context) -> Result<u8, AppError> {
    let cwd = current_directory()?;
    let workspace = Workspace::discover(&cwd)?;
    let key = workspace.as_ref().map_or_else(|| cwd.display().to_string(), Workspace::key);
    let (released, failures): (BTreeMap<_, _>, Vec<_>) = Store::affiliated(&ctx.paths, &key)?
        .into_iter()
        .filter_map(|(name, store)| store.try_update(|pool| release_workspace(pool, &key)).map(|(changed, member)| changed.then_some((name, (store, member)))).transpose())
        .partition_result();
    let cleanup = |checkout: Workspace| {
        let project = checkout.load_with(account::load(&ctx.paths)?)?;
        released.get(&project.name).into_iter().for_each(|(store, _)| supply::request(store, &project));
        Ok::<(), AppError>(())
    };
    workspace.filter(|_| !released.is_empty()).map(cleanup).transpose().unwrap_or_else(|error| {
        output::note(format_args!("could not reconcile the released sandboxes: {error}"));
        None
    });
    let sandboxes = released.values().filter_map(|(_, member)| member.as_ref().map(Named::from)).collect_vec();
    match failures.into_iter().reduce(|first, failure| {
        output::note(failure);
        first
    }) {
        Some(error) => {
            sandboxes.iter().for_each(|member| output::note(format_args!("released {member}")));
            Err(error.into())
        }
        None => {
            ctx.out.report(ReleaseReport { workspace: &key, released: !sandboxes.is_empty(), sandboxes: &sandboxes }, || {
                sandboxes.iter().for_each(|member| output::text(format_args!("released {member}; another workspace may use it now")));
                sandboxes.is_empty().then(|| output::text("this workspace holds no sandbox"));
            });
            Ok(0)
        }
    }
}

fn remove(ctx: &Context, selected: Option<&str>) -> Result<u8, AppError> {
    let pool = Pool::open(ctx)?;
    let held = pool.resolve(selected)?;
    let deletion = pool.discard(&held, Removal::Rm)?;
    let member = Named::from(&held);
    ctx.out.report(Removed { project: &pool.project.name, member, deleted: deletion.is_some(), deletion: deletion.as_ref() }, || match deletion {
        Some(_) => output::text(format_args!("deleted {member}")),
        None => output::text(format_args!("dropped the record of {}", held.name)),
    });
    Ok(0)
}
