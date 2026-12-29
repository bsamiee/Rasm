use core::mem;
use core::ops::ControlFlow::{self, Break, Continue};
use core::time::Duration;
use std::io;
use std::process::{ExitStatus, Stdio};

use backon::{BackoffBuilder as _, ExponentialBuilder};
use rasm_boat::ProviderError;
use rasm_boat::access::HostedPort;
use rasm_processes::Group;
use rasm_processes::streams::visit_lines;
use serde::Serialize;
use tokio::process::Command;
use tokio::runtime::Handle;
use tokio::time;
use tokio::time::Instant;

use super::CommandError;
use super::serve::ServiceMonitor;
use super::session::{Connection, RECONNECT_FOR, with_session};
use crate::Context;
use crate::cli::ServeArgs;
use crate::errors::{AppError, EXIT_TOOL_FAILURE};
use crate::output::{self, Named, Seconds};
use crate::pool::{self, Pool, lease, wait};
use crate::signals::Interrupts;
use crate::transport::{TransferError, forward_url, forwarding};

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

pub(super) fn hold(ctx: &Context, pool: &Pool<'_>, mut serve: ServeArgs) -> Result<u8, AppError> {
    let began = Instant::now();
    let reserved = mem::take(&mut serve.reserved);
    let (interrupted, held) = with_session(pool, None, "serve", |held, interrupts| {
        held.taken.member.id.as_ref().ok_or(CommandError::MemberPending)?;
        let exposed = serve.exposed(held)?;
        let desktop_url = serve.desktop.then(|| desktop_link(held)).transpose()?;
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

pub(super) fn desktop_link(held: &Connection<'_>) -> Result<String, AppError> {
    let sandbox = held.pool.provider.sandbox(&held.taken.target.alias);
    let url = wait::policy(Duration::from_mins(3)).retry_if(|| sandbox.desktop_link(), ProviderError::can_retry_access)?;
    output::note(format_args!("the desktop of {} is open at its signed link", Named::from(&held.taken.member)));
    Ok(url)
}

fn announce(ctx: &Context, held: &Connection<'_>, serve: &ServeArgs, exposed: &[HostedPort], desktop_url: Option<&str>, began: Instant) {
    let member = &held.taken.member;
    let holding = Holding { project: &held.pool.project.name, member: Named::from(member), urls: serve.urls(), exposed, desktop_url, ready_seconds: Seconds::since(began), serve };
    ctx.out.report(holding, || exposed.iter().map(|hosted| hosted.url.as_str()).chain(desktop_url).for_each(output::text));
    serve.forwards.iter().for_each(|forward| output::note(format_args!("forwarding {} on {}; here at {}; Ctrl-C to stop", forwarding(forward), Named::from(member), forward_url(forward))));
}

fn hold_forwards(ctx: &Context, held: &Connection<'_>, interrupts: &Interrupts, serve: &ServeArgs, first: impl FnOnce()) -> Result<u8, AppError> {
    let pauses = || ExponentialBuilder::new().with_min_delay(Duration::from_millis(500)).with_max_delay(Duration::from_secs(20)).without_max_times().build().enumerate();
    let (store, key, name) = (&held.pool.store, held.taken.target.alias.as_str(), &held.taken.member.name);
    let published = |started| lease::set_started(store, key, started);
    lease::serve(store, key, serve.service())?;
    let probe = ServiceMonitor::new(interrupts, None, held);
    let executor = Handle::current();
    wait::settle((Some(first), pauses(), Instant::now()), &mut |(mut announce, attempts, lost_at)| {
        let connected = executor.block_on(probe.while_running(connect(held, interrupts, serve, || {
            published(true)?;
            announce.take().map_or_else(|| output::note("reconnected; forwarding again"), |announce| announce());
            Ok(())
        })));
        let cleared = published(false);
        let (ready, end) = connected?;
        cleared?;
        let ended = core::fmt::from_fn(|out| match end {
            Continue(status) if let Some(code) = status.code() => write!(out, "exit {code}"),
            _ => out.write_str("a signal"),
        });
        match end {
            Break(status) => {
                announce.is_some().then(|| ctx.out.error(&CommandError::ForwardCancelled.into()));
                Ok(Break(status))
            }
            Continue(status) if announce.is_some() => Err(CommandError::ForwardLost { member: name.clone(), end: status }.into()),
            Continue(_) if !ready && lost_at.elapsed() >= RECONNECT_FOR => {
                output::note(format_args!("error: could not reconnect to {name} for {}s ({ended}); the forward is closed", RECONNECT_FOR.as_secs()));
                Ok(Break(EXIT_TOOL_FAILURE))
            }
            Continue(_) => {
                let lost = ready.then(Instant::now);
                let mut attempts = lost.map_or(attempts, |_| {
                    output::note(format_args!("the forward's SSH connection to {name} ended ({ended}); reconnecting"));
                    pauses()
                });
                let lost_at = lost.unwrap_or(lost_at);
                let (failures, pause) = attempts.next().unwrap_or_default();
                (failures > 0 && failures.is_multiple_of(3)).then(|| bring_up_again(held)).transpose()?;
                let waiting = async { Ok(time::timeout(pause, interrupts.raised_status()).await) };
                Ok(match executor.block_on(probe.while_running(waiting))? {
                    Ok(status) => Break(status),
                    Err(time::error::Elapsed { .. }) => Continue((announce, attempts, lost_at)),
                })
            }
        }
    })
}

async fn connect(held: &Connection<'_>, interrupts: &Interrupts, serve: &ServeArgs, on_ready: impl FnOnce() -> Result<(), AppError>) -> Result<(bool, ControlFlow<u8, ExitStatus>), AppError> {
    let failed = || TransferError::io("running ssh");
    let target = &held.taken.target;
    let mut command = Command::from(target.tunnel(serve.bindings()));
    command.arg("echo ready; exec cat >/dev/null").stdin(Stdio::piped()).stdout(Stdio::piped());
    let mut group = Group::spawn(command, Duration::ZERO).map_err(failed())?;
    let (stdin, stdout) = (group.stdin().take(), group.stdout().take());
    let greeted = async {
        let greeting = |line: &str| match line.trim() {
            "ready" => Break(()),
            _ => Continue(()),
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
        status = interrupts.raised_status() => {
            drop(stdin);
            tokio::select! {
                outcome = group.wait() => { outcome.map_err(failed())?; }
                () = time::sleep(Duration::from_secs(5)) => group.start_kill().map_err(failed())?,
            }
            Ok((ready, Break(status)))
        }
        exited = group.wait() => Ok((ready, Continue(exited.map_err(failed())?))),
    }
}

fn bring_up_again(held: &Connection<'_>) -> Result<(), AppError> {
    let Pool { store, paths, provider, .. } = held.pool;
    let member = &held.taken.member;
    let state = store.load()?;
    state.find(&member.name).filter(|current| current.id != member.id).map_or_else(
        || {
            drop(
                pool::connect(paths, provider, held.taken.target.alias.as_str(), true)
                    .inspect_err(|error| output::note(format_args!("could not bring {} up again ({error}); still trying", member.name))),
            );
            Ok(())
        },
        |current| Err(CommandError::Replaced { gone: member.name.clone(), member: current.name.clone() }.into()),
    )
}
