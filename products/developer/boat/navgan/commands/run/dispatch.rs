use core::mem;
use core::net::Ipv4Addr;
use core::time::Duration;
use std::collections::BTreeMap;
use std::path::PathBuf;

use rasm_ssh::forward::{Bind, Direction, Forward};
use rasm_ssh::{ForwardAction, Target};
use rasm_worktrees::Snapshot;
use tokio::time::Instant;
use uuid::Uuid;

use super::outcome::CopyBack;
use super::{Ran, Run};
use crate::cli::ServeArgs;
use crate::commands::serve::{ServiceMonitor, stopped_state};
use crate::commands::session::{Connection, RECONNECT_FOR};
use crate::commands::{CommandError, fetch};
use crate::errors::AppError;
use crate::output::Seconds;
use crate::pool::{Pool, Taken, lease};
use crate::runner::Spec;
use crate::runs::{Outcome, Served, StepRun};
use crate::signals;
use crate::stream::Stream;
use crate::sync::{self, Event, Reconnect, RunCredentials, RunEnd, RunInput, RunMode, Sink, Timing};
use crate::transport::{self, TransferError};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Default)]
struct Progress {
    external: BTreeMap<PathBuf, CopyBack>,
    synced: Option<Instant>,
    ready: Option<Seconds>,
    timing: Timing,
    steps: BTreeMap<String, StepRun>,
    cpu_model: Option<String>,
    listening: Vec<u16>,
    failed_step: Option<String>,
    hand_back: Option<String>,
    no_directory: bool,
    reattached: bool,
}

struct Watch<'run> {
    stream: &'run mut Stream,
    launched: &'run mut Option<Instant>,
    connection: &'run Connection<'run>,
    serve: Option<&'run ServeArgs>,
    opened: Vec<u16>,
    seen: Progress,
}

impl Sink for Watch<'_> {
    fn stdout(&mut self, bytes: &[u8]) { self.stream.stdout(bytes); }

    fn stderr(&mut self, bytes: &[u8]) { self.stream.stderr(bytes); }

    fn note(&mut self, message: core::fmt::Arguments<'_>) { self.stream.note(message); }

    fn event(&mut self, event: Event) {
        let connection = self.connection;
        match event {
            Event::Synced => _ = self.seen.synced.get_or_insert_with(Instant::now),
            Event::Launching(nonce) => connection.change_lease(|lease| lease.run = Some(nonce)).unwrap_or_else(|error| self.stream.note(format_args!("could not record the run: {error}"))),
            Event::Timing { timing, cpu_model } => (self.seen.timing, self.seen.cpu_model) = (timing, cpu_model),
            Event::Step { name, seconds, why } => drop(self.seen.steps.insert(name, StepRun { seconds: seconds.into(), why })),
            Event::NoDirectory => self.seen.no_directory = true,
            Event::HandBack(line) => self.seen.hand_back = Some(line),
            Event::Listening(port) => {
                match forward(&self.connection.taken.target, ForwardAction::Open, port) {
                    Ok(()) => {
                        self.opened.push(port);
                        self.stream.note(format_args!("the command listens on port {port}: it answers at 127.0.0.1:{port} here while the command runs, and other commands can use its sandbox"));
                    }
                    Err(error) => self.stream.note(format_args!("the command listens on port {port}, which could not be forwarded here: {error}")),
                }
                self.seen.listening.push(port);
                connection.change_lease(|lease| lease.shared = true).unwrap_or_else(|error| self.stream.note(format_args!("could not share the sandbox: {error}")));
            }
            Event::Ready if let Some(serve) = self.serve.filter(|_| self.seen.ready.is_none()) => {
                let after = self.launched.map_or_default(Seconds::since);
                self.seen.ready = Some(after);
                self.stream.note(serve.ready_message(after));
                self.stream.ready(&serve.urls());
            }
            Event::Started => {
                self.launched.get_or_insert_with(|| {
                    let at = Instant::now();
                    connection
                        .pool
                        .store
                        .member(&connection.taken.target.alias, |member| {
                            member.commands += 1;
                            member.last_workspace = Some(self.connection.pool.workspace.key());
                        })
                        .map_or_else(|error| self.stream.note(format_args!("could not count the command: {error}")), drop);
                    at
                });
                self.serve.map(|_| connection.set_started(true)).transpose().map_or_else(|error| self.stream.note(format_args!("could not publish serve forwards: {error}")), drop);
                self.stream.event(event);
            }
            Event::Reattached => {
                self.seen.reattached = true;
                self.stream.event(event);
            }
            Event::FailedStep(step) => {
                self.stream.event(Event::FailedStep(step.clone()));
                self.seen.failed_step = Some(step);
            }
            Event::Ready | Event::Other(_) => self.stream.event(event),
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn drive(run: &mut Run<'_>, spec: Option<&Spec>, connection: &mut Connection<'_>) -> Result<Ran, AppError> {
    run.prepare(connection)?;
    let Pool { workspace, project, .. } = connection.pool;
    let credentials = RunCredentials::gather(&workspace.worktree, &project.config.run, project.passed_env());
    let lacks_token = project.config.run.github_token && credentials.github_token.is_none();
    lacks_token.then(|| run.stream.note("[run] github_token is on but no GitHub token was found (set GH_TOKEN or run `gh auth login`); the command runs without one"));
    run.record.passed_env = credentials.passed.iter().map(|(variable, _)| variable.clone()).collect();
    run.record.execution.git_identity = Some(credentials.has_identity());
    run.record.execution.github_token = Some(credentials.github_token.is_some());

    let interrupts = signals::install()?;
    let mut probe = ServiceMonitor::new(&interrupts, run.serve.as_ref(), connection);
    run.lapped(|phases| &mut phases.load);
    let snapshot = workspace.snapshot()?;
    run.lapped(|phases| &mut phases.snapshot);
    run.record.tree = Some(snapshot.tree);
    let send = |attempt: &mut Run<'_>, held: &Connection<'_>, monitor: &ServiceMonitor<'_>| dispatch(attempt, &snapshot, spec, &credentials, held, monitor);
    let first = send(run, connection, &probe)?;
    let (initial, progress) = &first;
    let pending = run.launched.is_none() && !initial.cancelled && interrupts.exit_status().is_none();
    let reopen = |attempt: &mut Run<'_>, held: &mut Connection<'_>, monitor: &mut ServiceMonitor<'_>| {
        held.again()?.then(|| attempt.prepare(held)).transpose()?;
        monitor.stopped.clone_from(&held.stopped);
        attempt.lapped(|phases| &mut phases.connect);
        send(attempt, held, monitor)
    };
    let original = &connection.taken;
    let name = &original.member.name;
    let ((mirrored, seen), retried) = match (pending, &initial.end, &connection.start) {
        (true, RunEnd::Lost { status: Some(255) }, _) if original.target.repair_master() => {
            run.stream.note("replaced a stale SSH control master before the command started");
            (send(run, connection, &probe)?, true)
        }
        (true, RunEnd::Lost { status: Some(255) }, None) => {
            run.stream.note(format_args!("the connection to {name} ended before the command started (ssh exit 255); reconnecting and starting it"));
            (reopen(run, connection, &mut probe)?, true)
        }
        (true, RunEnd::Done(_) | RunEnd::Lost { .. }, None) if progress.failed_step.is_some() && run.base_warning.is_some() => {
            run.stream.note(format_args!("{name} started from another base and its steps fail; running the command on another sandbox"));
            lease::mark_broken(&connection.pool.store, original.target.alias.as_str(), "its steps fail on an older base")?;
            (reopen(run, connection, &mut probe)?, false)
        }
        (_, RunEnd::Done(_) | RunEnd::Lost { .. }, _) => (first, false),
    };
    let Taken { target, member, .. } = &connection.taken;
    let end = match mirrored.end {
        RunEnd::Done(finished) => Ok(Some(finished)),
        RunEnd::Lost { .. } if mirrored.cancelled => Ok(None),
        RunEnd::Lost { status: Some(255) }
            if run.launched.is_some()
                && let Some(state) = stopped_state(connection) =>
            Err(CommandError::SandboxStopped { id: target.alias.clone(), state }),
        RunEnd::Lost { status: Some(255) } => Err(CommandError::SessionLost { member: member.name.clone() }),
        RunEnd::Lost { status: Some(code) } => Err(CommandError::RunFailed { member: member.name.clone(), code }),
        RunEnd::Lost { status: None } => Err(CommandError::Cut { connection: member.name.clone() }),
    }?;
    let interrupted = interrupts.exit_status();
    let outcome = Outcome {
        cancelled: interrupted.is_some() || mirrored.cancelled,
        retried,
        reattached: run.serve.is_none().then_some(seen.reattached),
        prep_seconds: run.launched.map(|at| at.duration_since(run.began).into()),
        failed_step: seen.failed_step,
        cpu_steal_percent: end.as_ref().and_then(|finished| finished.cpu_steal_percent),
        resources: end.as_ref().map_or_default(|finished| finished.resources),
        served: run.serve.as_ref().map(|_| Served { capped: probe.fired(), ready_seconds: seen.ready }),
    };
    run.record.hand_back = seen.hand_back.filter(|_| end.is_some() && !outcome.cancelled);
    Ok(Ran { external: seen.external, mirrored: sync::Outcome { end, ..mirrored }, outcome, interrupted })
}

fn dispatch(
    run: &mut Run<'_>,
    snapshot: &Snapshot<'_>,
    spec: Option<&Spec>,
    credentials: &RunCredentials,
    connection: &Connection<'_>,
    probe: &ServiceMonitor<'_>,
) -> Result<(sync::Outcome<RunEnd>, Progress), AppError> {
    let Taken { member, target, .. } = &connection.taken;
    run.serve.as_ref().map(|serve| connection.serve(serve.service())).transpose()?;
    let nonce = Uuid::new_v4();
    let operands = fetch::send(target, &run.record.caller.paths, nonce)?;
    let scratch = run.record.caller.scratch.as_deref().map(|path| fetch::scratch(target, path, nonce)).transpose()?;

    let request = connection.request(snapshot);
    let id = target.alias.as_str();
    let repair = || match stopped_state(connection) {
        Some(state) => Err(CommandError::SandboxStopped { id: id.to_owned(), state }.into()),
        None if target.answers() || target.repair_master() => Ok(true),
        None => match connection.pool.connect(target) {
            Ok(()) => Ok(true),
            Err(error) => {
                crate::output::note(format_args!("could not reconnect to {id}: {error}"));
                Ok(false)
            }
        },
    };
    let serve = run.serve.as_mut().map(|serve| -> &ServeArgs {
        serve.reserved.clear();
        serve
    });
    let mode = serve.map_or(RunMode::Run { reconnect: Some(Reconnect { repair: &repair, window: RECONNECT_FOR }) }, RunMode::Serve);
    let call = &run.record.execution.call;
    let input = RunInput { nonce, caller: &run.record.caller, command: &call.command, credentials, workspace: call.workspace.as_deref(), mode };
    let mut watch = Watch { stream: &mut run.stream, launched: &mut run.launched, connection, serve, opened: Vec::new(), seen: Progress::default() };
    let mirrored = sync::run_command(&connection.host(spec), &request, &input, &mut watch, probe);
    let Watch { opened, mut seen, .. } = watch;
    opened.into_iter().for_each(|port| forward(target, ForwardAction::Cancel, port).unwrap_or_else(|error| run.stream.note(format_args!("could not close the forward: {error}"))));

    let mirrored = mirrored?;
    drop(scratch.filter(|_| matches!(mirrored.end, RunEnd::Done(_))).map(mem::DropGuard::dismiss));
    let succeeded = !mirrored.cancelled && probe.interrupts.exit_status().is_none() && matches!(&mirrored.end, RunEnd::Done(finished) if finished.exit_code == 0);
    seen.external = operands
        .into_iter()
        .filter(|_| succeeded)
        .filter_map(|operand| {
            let changes = operand.changes(&connection.pool.workspace.worktree).transpose()?;
            let path = operand.path.to_owned();
            Some((path, CopyBack::external(&mut run.stream, operand.path, changes)))
        })
        .collect();
    let Timing { blocked, apply, steps } = seen.timing;
    let (began, phases) = (run.lapped, &mut run.record.execution.phases);
    match (seen.synced, run.launched) {
        (Some(synced), Some(started)) => {
            phases.blocked += blocked;
            phases.apply += apply;
            phases.steps += steps;
            phases.transfer += synced.duration_since(began).saturating_sub(blocked + apply);
            phases.launch += started.duration_since(synced).saturating_sub(steps);
        }
        _ => phases.transfer += began.elapsed(),
    }
    run.lapped = Instant::now();
    (run.record.execution.steps, run.record.cpu_model, run.record.listening) = (mem::take(&mut seen.steps), seen.cpu_model.take(), mem::take(&mut seen.listening));
    (!seen.no_directory)
        .ok_or_else(|| CommandError::NoDirectory { member: member.name.clone(), directory: run.record.caller.directory.clone().unwrap_or_else(|| connection.pool.project.checkout.clone()) })?;
    Ok((mirrored, seen))
}

fn forward(target: &Target, action: ForwardAction, port: u16) -> Result<(), TransferError> {
    let step = format!("the {action} of port {port}");
    let forward = Forward::new(Direction::Local, Bind::Address(Ipv4Addr::LOCALHOST.into()), port, port);
    let answer = transport::output(target.forward_command(action, &forward), &[], &step, Duration::MAX)?;
    transport::completed(&answer, step)
}
