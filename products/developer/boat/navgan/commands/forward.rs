use core::ops::ControlFlow;
use core::time::Duration;
use core::{iter, mem};
use std::io;
use std::process::{ExitStatus, Stdio};
use std::time::Instant;

use backon::{BackoffBuilder as _, ExponentialBuilder};
use rasm_boat::{BusyReason, ErrorKind, HostedPort};
use rasm_processes::Group;
use rasm_processes::streams::visit_lines;
use rasm_ssh::Multiplexing;
use serde::Serialize;
use tokio::process::Command;
use tokio::runtime::Handle;
use tokio::time;

use super::CommandError;
use super::serve::CapProbe;
use super::session::{Connection, with_session};
use crate::Context;
use crate::cli::ServeArgs;
use crate::errors::{AppError, EXIT_TOOL_FAILURE};
use crate::output::{self, Named, Seconds};
use crate::pool::{self, Pool, lease, wait};
use crate::signals::Interrupts;
use crate::state::Member;
use crate::transport::{TransferError, forward_url, forwarding};

// --- [VALUES] --------------------------------------------------------------------------

const RECONNECT_FOR: Duration = Duration::from_mins(10);

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Serialize)]
struct Holding<'held> {
    project: &'held str,
    member: Named<'held>,
    urls: Vec<String>,
    exposed: &'held [HostedPort],
    desktop_url: Option<&'held str>,
    ready_seconds: Seconds,
    #[serde(flatten)]
    serve: &'held ServeArgs,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn hold(ctx: &Context, pool: Pool<'_>, mut serve: ServeArgs) -> Result<u8, AppError> {
    let began = Instant::now();
    let reserved = mem::take(&mut serve.reserved);
    let (interrupted, held) = with_session(&pool, None, "serve", |held, interrupts| {
        let member = &held.taken.member;
        let id = member.id.as_deref().ok_or(CommandError::MemberPending)?;
        let exposed = serve.exposed(ctx, member)?;
        let desktop_url = serve.desktop.then(|| desktop_link(member, id)).transpose()?;
        drop(reserved);
        let serve = &serve;
        let announce = move || announce(ctx, held, serve, &exposed, desktop_url.as_deref(), began);
        match (serve.forwards.as_slice(), serve.reverses.as_slice()) {
            ([], []) => {
                announce();
                Ok(0)
            }
            _ => hold_forwards(ctx, held, interrupts, serve, announce),
        }
    })?;
    held.map(|status| interrupted.unwrap_or(status))
}

pub(super) fn desktop_link(member: &Member, id: &str) -> Result<String, AppError> {
    let provider = crate::provider::connect()?;
    let starting = |kind: &ErrorKind| wait::transient(kind) || matches!(kind, ErrorKind::NotRunning | ErrorKind::Busy { reason: BusyReason::Starting, .. });
    let url = wait::retry_for(Duration::from_mins(3), starting, || provider.desktop_link(id))?;
    output::note(format_args!("the desktop of {} is open at its signed link", Named::from(member)));
    Ok(url)
}

fn announce(ctx: &Context, held: &Connection<'_>, serve: &ServeArgs, exposed: &[HostedPort], desktop_url: Option<&str>, began: Instant) {
    let member = &held.taken.member;
    let holding = Holding { project: &held.pool.project.name, member: Named::from(member), urls: serve.urls(), exposed, desktop_url, ready_seconds: Seconds::since(began), serve };
    ctx.out.report(holding, || exposed.iter().map(|hosted| hosted.url.as_str()).chain(desktop_url).for_each(|url| output::text(url)));
    serve.forwards.iter().for_each(|forward| output::note(format_args!("forwarding {} on {}; here at {}; Ctrl-C to stop", forwarding(forward), Named::from(member), forward_url(forward))));
}

fn hold_forwards(ctx: &Context, held: &Connection<'_>, interrupts: &Interrupts, serve: &ServeArgs, announce: impl FnOnce()) -> Result<u8, AppError> {
    let pauses = || ExponentialBuilder::new().with_min_delay(Duration::from_millis(500)).with_max_delay(Duration::from_secs(20)).without_max_times().build().enumerate();
    let (store, key, name) = (&held.pool.store, &held.taken.member.create_key, &held.taken.member.name);
    let published = |started| lease::set_started(store, key, started);
    lease::serve(store, key, serve.service())?;
    let probe = CapProbe::new(interrupts, None);
    let executor = Handle::current();
    iter::repeat(())
        .try_fold((Some(announce), pauses(), Instant::now()), |(mut announce, attempts, lost_at), ()| {
            let step = || {
                let (ready, end) = executor.block_on(connect(held, interrupts, serve, || {
                    published(true)?;
                    probe.arm(held.id(), &held.pool.provider, store, held.pool.project.settings.idle_seconds());
                    announce.take().map_or_else(|| output::note("reconnected; forwarding again"), |announce| announce());
                    Ok(())
                }))?;
                published(false)?;
                let status = match end {
                    ControlFlow::Continue(status) => status,
                    ControlFlow::Break(status) => {
                        announce.is_some().then(|| ctx.out.error(&CommandError::ForwardCancelled.into()));
                        return Ok(ControlFlow::Break(status));
                    }
                };
                let ended = core::fmt::from_fn(|out| match status.code() {
                    Some(code) => write!(out, "exit {code}"),
                    None => out.write_str("a signal"),
                });
                announce.is_none().ok_or_else(|| CommandError::ForwardLost { member: name.clone(), end: ended.to_string() })?;
                let (mut attempts, lost_at) = match ready {
                    true => {
                        output::note(format_args!("the forward's SSH connection to {name} ended ({ended}); reconnecting"));
                        (pauses(), Instant::now())
                    }
                    false => (attempts, lost_at),
                };
                match lost_at.elapsed() >= RECONNECT_FOR {
                    true => {
                        output::note(format_args!("error: could not reconnect to {name} for {}s ({ended}); the forward is closed", RECONNECT_FOR.as_secs()));
                        Ok(ControlFlow::Break(EXIT_TOOL_FAILURE))
                    }
                    false => {
                        let (failures, pause) = attempts.next().unwrap_or_default();
                        (failures > 0 && failures.is_multiple_of(3)).then(|| bring_up_again(held)).transpose()?;
                        Ok(executor.block_on(time::timeout(pause, interrupts.raised())).map_or(ControlFlow::Continue((announce, attempts, lost_at)), ControlFlow::Break))
                    }
                }
            };
            match step() {
                Ok(ControlFlow::Continue(state)) => ControlFlow::Continue(state),
                Ok(ControlFlow::Break(status)) => ControlFlow::Break(Ok(status)),
                Err(error) => ControlFlow::Break(Err(error)),
            }
        })
        .break_value()
        .unwrap_or(Ok(EXIT_TOOL_FAILURE))
}

async fn connect(held: &Connection<'_>, interrupts: &Interrupts, serve: &ServeArgs, on_ready: impl FnOnce() -> Result<(), AppError>) -> Result<(bool, ControlFlow<u8, ExitStatus>), AppError> {
    let failed = || TransferError::io("running ssh");
    let target = &held.taken.target;
    let mut command = Command::from(target.command(Multiplexing::Dedicated, serve.ssh_options().chain(["-T".to_owned()])));
    command.arg("echo ready; exec cat >/dev/null").stdin(Stdio::piped()).stdout(Stdio::piped());
    let mut group = Group::spawn(command, Duration::ZERO).map_err(failed())?;
    let (stdin, stdout) = (group.stdin().take(), group.stdout().take());
    let greeted = async {
        let greeting = |line: &str| match line.trim() {
            "ready" => ControlFlow::Break(()),
            _ => ControlFlow::Continue(()),
        };
        visit_lines(stdout.ok_or(io::ErrorKind::BrokenPipe)?, u64::MAX, greeting).await.map(|greeted| greeted.is_some())
    };
    let ready = tokio::select! {
        _ = interrupts.raised() => false,
        reached = greeted => reached.map_err(failed())?,
    };
    ready.then(on_ready).transpose()?;
    tokio::select! {
        biased;
        status = interrupts.raised() => {
            drop(stdin);
            drop(time::timeout(Duration::from_secs(5), group.wait()).await);
            Ok((ready, ControlFlow::Break(status)))
        }
        exited = group.wait() => Ok((ready, ControlFlow::Continue(exited.map_err(failed())?))),
    }
}

fn bring_up_again(held: &Connection<'_>) -> Result<(), AppError> {
    let Pool { store, paths, provider, .. } = held.pool;
    let member = &held.taken.member;
    let state = store.load()?;
    state.find(&member.name).filter(|current| current.id != member.id).map_or_else(
        || {
            drop(pool::connect(paths, provider, held.id(), true).inspect_err(|error| output::note(format_args!("could not bring {} up again ({error}); still trying", member.name))));
            Ok(())
        },
        |current| Err(CommandError::Replaced { gone: member.name.clone(), member: current.name.clone() }.into()),
    )
}
