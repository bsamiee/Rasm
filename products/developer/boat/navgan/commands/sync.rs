use core::fmt;
use std::io;

use bstr::ByteSlice as _;
use bytesize::ByteSize;
use rasm_worktrees::History;
use serde::Serialize;
use tokio::time::Instant;

use super::session::Connection;
use crate::Context;
use crate::errors::{AppError, Failure};
use crate::output::{self, Named, Seconds};
use crate::pool::{Pool, Want};
use crate::project::Workspace;
use crate::runner::Spec;
use crate::state::{Lease, LeaseKind};
use crate::sync::{self, MirrorState, PackRoute};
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

pub(super) fn run(ctx: &Context, revision: Option<&str>) -> Result<u8, AppError> {
    let began = Instant::now();
    let (workspace, project) = Workspace::open(&ctx.paths, revision)?;
    workspace.head()?;
    let want = revision.map_or(Want::Own, |_| Want::Spare);
    let pool = Pool::of(ctx, workspace, project)?;
    let mut connection = Connection::open(&pool, want, Lease::new(LeaseKind::Session, "sync"))?;
    let (status, sync) = match synced(ctx, &mut connection, began) {
        Ok(sync) => (Ok(0), Some(sync)),
        Err(error) => (Err(error), None),
    };
    connection.finish(|member| sync.into_iter().for_each(|sync| member.sync = sync));
    status
}

fn synced(ctx: &Context, connection: &mut Connection<'_>, began: Instant) -> Result<MirrorState, AppError> {
    let Pool { workspace, project, .. } = connection.pool;
    let history = project.config.sync.history;
    let snapshot = workspace.snapshot()?;
    let spec = Spec::new(&project.config, []);
    let load = |held: &Connection<'_>| sync::mirror(&held.pool.host(&held.taken.target, &held.taken.member, spec.as_ref()), &held.request(&snapshot), &mut io::stderr());
    let outcome = match load(connection) {
        Err(error) if connection.taken.warm && matches!(error.cause.as_ref(), Failure::Transfer(TransferError::Connection)) => {
            output::note(format_args!("the connection to {} was stale; reconnecting", connection.taken.member.name));
            _ = connection.taken.target.close_master();
            connection.again()?;
            load(connection)
        }
        sent => sent,
    }?;

    let sync::Outcome { pack_bytes, pack_route, upload_fallback, full_retry, .. } = &outcome;
    let (member, seconds) = (&connection.taken.member, Seconds::since(began));
    let branch = snapshot.branch.as_ref().map(|name| name.to_str_lossy());
    ctx.out.report(
        Synced {
            project: &project.name,
            workspace: &workspace.key(),
            member: Named::from(member),
            checkout: &project.checkout,
            head: &snapshot.head.to_string(),
            branch: branch.as_deref(),
            wip: &snapshot.commit.to_string(),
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
                "loaded {} at {} into {} {}: sent {bytes}{}, {seconds}",
                branch.as_deref().unwrap_or("detached"),
                snapshot.head.to_hex_with_len(10),
                Named::from(member),
                project.checkout,
                match pack_route {
                    PackRoute::SignedUrl => " by signed upload",
                    PackRoute::None | PackRoute::Ssh => "",
                },
            ));
            upload_fallback.iter().for_each(|reason| output::note(format_args!("the signed upload failed ({reason}); the pack went over SSH instead")));
            full_retry.then(|| output::note("the sandbox lacked objects it was thought to have, so a full pack was sent"));
        },
    );
    Ok(outcome.sync)
}
