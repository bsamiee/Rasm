use itertools::Itertools as _;
use rasm_boat::lifecycle::Deletion;
use serde::Serialize;

use crate::cli::{RmArgs, Task};
use crate::errors::AppError;
use crate::output::{self, Named};
use crate::pool::{Fleet, Pool, lease};
use crate::project::{Workspace, current_directory};
use crate::runs::Removal;
use crate::state::{Member, StateError, Store};
use crate::{Context, provider, system};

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
    let release = |(project, store): (String, Store)| {
        let members = store.update(|pool| pool.release(&key))?;
        let ids = members.iter().filter(|member| member.released()).filter_map(|member| member.id.clone()).collect_vec();
        (!ids.is_empty()).then(|| lease::detach(Task::Prune { project, ids }));
        Ok::<_, StateError>(members)
    };
    let (released, failures): (Vec<_>, Vec<_>) = Store::affiliated(&ctx.paths, &key)?.map(|entry| entry.and_then(release)).partition_result();
    let sandboxes = released.iter().flatten().map(Named::from).collect_vec();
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
                sandboxes.iter().for_each(|member| output::text(format_args!("released this checkout’s assignment to {member}")));
                sandboxes.is_empty().then(|| output::text("this workspace holds no sandbox"));
            });
            Ok(0)
        }
    }
}

pub(super) fn prune(ctx: &Context, project: &str, ids: &[String]) -> Result<u8, AppError> {
    let store = Store::new(&ctx.paths, project);
    let provider = provider::connect()?;
    let fleet = Fleet { paths: &ctx.paths, project, store: &store, provider: &provider };
    let owned = fleet.list()?;
    let released = |member: &Member| member.released() && member.id.as_ref().is_some_and(|id| ids.contains(id) && owned.iter().any(|sandbox| &sandbox.id == id && sandbox.owned()));
    let candidates = store.update(|state| {
        let now = system::now_ms();
        let idle = !state.has_no_start(now) && state.live_requests().next().is_none();
        let surplus = state.pool().filter(|member| idle && released(member)).filter_map(|member| member.id.clone()).collect_vec();
        state.retire(surplus, now).collect_vec()
    })?;
    fleet.retire(candidates);
    Ok(0)
}

fn remove(ctx: &Context, selected: Option<&str>) -> Result<u8, AppError> {
    let pool = Pool::open(ctx)?;
    let held = pool.resolve(selected)?;
    let deletion = pool.fleet().discard(&held, Removal::Rm)?;
    let member = Named::from(&held);
    ctx.out.report(Removed { project: &pool.project.name, member, deleted: deletion.is_some(), deletion: deletion.as_ref() }, || match deletion {
        Some(_) => output::text(format_args!("deleted {member}")),
        None => output::text(format_args!("dropped the record of {}", held.name)),
    });
    Ok(0)
}
