use core::fmt;
use std::io;
use std::time::Instant;

use bytesize::ByteSize;
use rasm_worktrees::{History, Worktree};
use serde::Serialize;

use super::runner_host;
use super::session::Connection;
use crate::Context;
use crate::errors::{AppError, Failure};
use crate::output::{self, Named, Seconds};
use crate::pool::{Pool, Taken, Want};
use crate::runner::Spec;
use crate::state::{Lease, LeaseKind};
use crate::sync::{self, Held, MirrorRequest, PackRoute};
use crate::transport::TransferError;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Serialize)]
struct Synced<'sync> {
    project: &'sync str,
    workspace: &'sync str,
    member: Named<'sync>,
    checkout: &'sync str,
    head: &'sync str,
    branch: Option<&'sync str>,
    wip: &'sync str,
    tree: &'sync str,
    history: History,
    #[serde(flatten)]
    sent: &'sync sync::Outcome<String>,
    seconds: Seconds,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn run(ctx: &Context) -> Result<u8, AppError> {
    let (began, pool) = (Instant::now(), Pool::open(ctx)?);
    Worktree::read(&pool.workspace.root)?;
    let mut connection = Connection::open(&pool, Want::Own, Lease::new(LeaseKind::Session, "sync"))?;
    let (status, sync) = match synced(ctx, &mut connection, began) {
        Ok(sync) => (Ok(0), Some(sync)),
        Err(error) => (Err(error), None),
    };
    connection.finish(|member| sync.into_iter().for_each(|sync| member.sync = sync));
    status
}

fn synced(ctx: &Context, connection: &mut Connection<'_>, began: Instant) -> Result<Held, AppError> {
    let Pool { workspace, project, .. } = connection.pool;
    let (info, history) = (Worktree::read(&workspace.root)?, project.config.sync.history);
    let snapshot = sync::STORAGE.snapshot(&info)?;
    let spec = Spec::new(project);
    let load = |Taken { member, target, .. }: &Taken| {
        let request = MirrorRequest { project: &project.name, info: &info, snapshot: &snapshot, history, held: &member.sync };
        sync::mirror(&runner_host(target, member, Some(spec.clone()), None), &request, &mut io::stderr())
    };
    let outcome = match load(&connection.taken) {
        Err(error) if connection.taken.warm && matches!(error.cause.as_ref(), Failure::Transfer(TransferError::Connection)) => {
            output::note(format_args!("the connection to {} was stale; reconnecting", connection.taken.member.name));
            connection.taken.target.close_master();
            connection.again()?;
            load(&connection.taken)
        }
        sent => sent,
    }?;

    let sync::Outcome { pack_bytes, pack_route, upload_fallback, full_retry, .. } = &outcome;
    let (member, seconds) = (&connection.taken.member, Seconds::since(began));
    ctx.out.report(
        Synced {
            project: &project.name,
            workspace: &workspace.key(),
            member: Named::from(member),
            checkout: &project.checkout,
            head: &info.head,
            branch: info.branch.as_deref(),
            wip: &snapshot.commit,
            tree: &outcome.end,
            history,
            sent: &outcome,
            seconds,
        },
        || {
            let bytes = fmt::from_fn(|out| match *pack_bytes {
                0 => out.write_str("no new objects"),
                bytes => write!(out, "{}", ByteSize(bytes).display().iec()),
            });
            output::text(format_args!(
                "loaded {} at {:.10} into {} {}: sent {bytes}{}, {seconds}",
                info.branch.as_deref().unwrap_or("detached"),
                info.head,
                Named::from(member),
                project.checkout,
                (*pack_route == PackRoute::SignedUrl).then_some(" by signed upload").unwrap_or_default(),
            ));
            upload_fallback.iter().for_each(|reason| output::note(format_args!("the signed upload failed ({reason}); the pack went over SSH instead")));
            full_retry.then(|| output::note("the sandbox lacked objects it was thought to have, so a full pack was sent"));
        },
    );
    Ok(outcome.sync)
}
