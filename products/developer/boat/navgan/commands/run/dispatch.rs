use core::mem;
use core::net::Ipv4Addr;
use core::time::Duration;
use std::collections::BTreeMap;
use std::time::Instant;

use rasm_ssh::forward::{Bind, Direction, Forward};
use rasm_ssh::{ForwardAction, Target};
use rasm_worktrees::{Snapshot, Worktree};

use super::{Ran, Run};
use crate::base::member_warning;
use crate::cli::ServeArgs;
use crate::commands::serve::{CapProbe, stopped_state};
use crate::commands::session::Connection;
use crate::commands::{CommandError, fetch, runner_host};
use crate::errors::AppError;
use crate::output::Seconds;
use crate::pool::{self, Taken, lease};
use crate::provider;
use crate::runner::Spec;
use crate::runs::{Outcome, Served, StepRun};
use crate::signals::Interrupts;
use crate::stream::Stream;
use crate::sync::{self, Event, MirrorRequest, Reconnect, RunCredentials, RunEnd, RunInput, RunMode, Sink, Timing};
use crate::transport::{self, TransferError, text};

// --- [VALUES] --------------------------------------------------------------------------

const RECONNECT_WINDOW: Duration = Duration::from_mins(10);

// --- [TYPES] ---------------------------------------------------------------------------

enum TransportRetry {
    None,
    RenewMaster,
    Reconnect,
}

#[derive(Default)]
struct Progress {
    synced: Option<Instant>,
    started: Option<Instant>,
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
    connection: &'run Connection<'run>,
    serve: Option<&'run ServeArgs>,
    probe: &'run CapProbe<'run>,
    seen: Progress,
}

impl Sink for Watch<'_> {
    fn stdout(&mut self, bytes: &[u8]) { self.stream.stdout(bytes); }

    fn stderr(&mut self, bytes: &[u8]) { self.stream.stderr(bytes); }

    fn note(&mut self, message: &str) { self.stream.note(message); }

    fn event(&mut self, event: Event) {
        let key = &self.connection.taken.member.create_key;
        match event {
            Event::Synced => _ = self.seen.synced.get_or_insert_with(Instant::now),
            Event::Launching(nonce) => lease::record_run(&self.connection.pool.store, key, &nonce).unwrap_or_else(|error| self.stream.note(format_args!("could not record the run: {error}"))),
            Event::Timing { timing, cpu_model } => (self.seen.timing, self.seen.cpu_model) = (timing, cpu_model),
            Event::Step { name, seconds, why } => drop(self.seen.steps.insert(name, StepRun { seconds: seconds.into(), why })),
            Event::NoDirectory => self.seen.no_directory = true,
            Event::HandBack(line) => self.seen.hand_back = Some(line),
            Event::Listening(port) => {
                match forward(&self.connection.taken.target, ForwardAction::Open, port) {
                    Ok(()) => self.stream.note(format_args!("the command listens on port {port}: it answers at 127.0.0.1:{port} here while the command runs, and other commands can use its sandbox")),
                    Err(error) => self.stream.note(format_args!("the command listens on port {port}, which could not be forwarded here: {error}")),
                }
                self.seen.listening.push(port);
                lease::share(&self.connection.pool.store, key).unwrap_or_else(|error| self.stream.note(format_args!("could not share the sandbox: {error}")));
            }
            Event::Ready if let Some(serve) = self.serve.filter(|_| self.seen.ready.is_none()) => {
                let after = self.seen.started.map_or_default(Seconds::since);
                self.seen.ready = Some(after);
                self.stream.note(serve.ready_message(after));
                self.stream.ready(&serve.urls());
            }
            event => {
                match &event {
                    Event::Reattached => self.seen.reattached = true,
                    Event::FailedStep(step) => self.seen.failed_step = Some(step.clone()),
                    Event::Started => {
                        let pool = self.connection.pool;
                        self.probe.arm(self.connection.id(), &pool.provider, &pool.store, pool.project.settings.idle_seconds());
                        self.seen.started.get_or_insert_with(Instant::now);
                        self.serve.is_some().then(|| {
                            lease::set_started(&self.connection.pool.store, key, true).unwrap_or_else(|error| self.stream.note(format_args!("could not publish serve forwards: {error}")));
                        });
                    }
                    _ => {}
                }
                self.stream.event(event);
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn drive(run: &mut Run<'_>, info: Worktree, spec: &Spec, credentials: &RunCredentials, connection: &mut Connection<'_>) -> Result<Ran, AppError> {
    let interrupts = Interrupts::install()?;
    let probe = CapProbe::new(&interrupts, run.serve.as_ref());
    let (mirrored, seen) = dispatch(run, &info, spec, credentials, connection, &probe)?;
    let retry = match (&mirrored.end, seen.started, mirrored.cancelled, interrupts.exit_status()) {
        (RunEnd::Lost { status: Some(255) }, None, false, None) if connection.taken.target.repair_master() => TransportRetry::RenewMaster,
        (RunEnd::Lost { status: Some(255) }, None, false, None) if connection.start.is_none() => TransportRetry::Reconnect,
        _ => TransportRetry::None,
    };
    let outdated = seen.failed_step.is_some() && run.base_warning.is_some() && connection.start.is_none();
    let name = &connection.taken.member.name;
    match (&retry, outdated) {
        (TransportRetry::RenewMaster, _) => run.stream.note("replaced a stale SSH control master before the command started"),
        (TransportRetry::Reconnect, _) => run.stream.note(format_args!("the connection to {name} ended before the command started (ssh exit 255); reconnecting and starting it")),
        (TransportRetry::None, true) => {
            run.stream.note(format_args!("{name} started from another base and its steps fail; running the command on another sandbox"));
            lease::mark_broken(&connection.pool.store, connection.id(), "its steps fail on an older base")?;
        }
        (TransportRetry::None, false) => {}
    }
    (matches!(retry, TransportRetry::Reconnect) || outdated)
        .then(|| {
            connection.again()?;
            run.base_warning = member_warning(&connection.taken.member, connection.pool.store.load()?.base_chosen.as_deref());
            run.lapped(|phases| &mut phases.connect);
            Ok::<(), AppError>(())
        })
        .transpose()?;
    let retried = !matches!(retry, TransportRetry::None);
    let (mirrored, seen) = match (retried, outdated) {
        (false, false) => (mirrored, seen),
        _ => dispatch(run, &info, spec, credentials, connection, &probe)?,
    };
    let lost = |status: Option<i32>| {
        let (id, member) = (connection.id().to_owned(), connection.taken.member.name.clone());
        match ((status == Some(255) && seen.started.is_some()).then(|| stopped_state(&id)).flatten(), status) {
            (Some(state), _) => CommandError::SandboxStopped { id, state },
            (None, Some(255)) => CommandError::SessionLost(member),
            (None, Some(code)) => CommandError::RunFailed { member, code },
            (None, None) => CommandError::Cut(member),
        }
    };
    let finished = match &mirrored.end {
        RunEnd::Done(finished) => Ok(Some(finished)),
        RunEnd::Lost { .. } if mirrored.cancelled => Ok(None),
        RunEnd::Lost { status } => Err(lost(*status)),
    }?;
    let interrupted = interrupts.exit_status();
    let outcome = Outcome {
        cancelled: interrupted.is_some(),
        retried,
        reattached: run.serve.is_none().then_some(seen.reattached),
        prep_seconds: seen.started.map(|at| at.duration_since(run.began).into()),
        failed_step: seen.failed_step,
        cpu_steal_percent: finished.and_then(|finished| finished.cpu_steal_percent),
        resources: finished.map_or_default(|finished| finished.resources),
        served: run.serve.as_ref().map(|_| Served { capped: probe.fired(), ready_seconds: seen.ready }),
    };
    Ok(Ran { mirrored, outcome, hand_back: seen.hand_back, info, interrupted })
}

fn dispatch(run: &mut Run<'_>, info: &Worktree, spec: &Spec, credentials: &RunCredentials, connection: &Connection<'_>, probe: &CapProbe<'_>) -> Result<(sync::Outcome<RunEnd>, Progress), AppError> {
    let (project, Taken { member, target, .. }) = (&connection.pool.project, &connection.taken);
    run.serve.as_ref().map(|serve| lease::serve(&connection.pool.store, &member.create_key, serve.service())).transpose()?;
    run.lapped(|phases| &mut phases.load);
    let snapshot = match &run.commit {
        Some(_) => Snapshot::committed(info),
        None => sync::STORAGE.snapshot(info),
    }?;
    run.lapped(|phases| &mut phases.snapshot);
    run.record.tree = Some(snapshot.tree.clone());
    fetch::send(target, &run.record.caller.paths)?;
    let dedicated = run.serve.as_mut().map(|serve| {
        serve.reserved.clear();
        serve.ssh_options().collect()
    });

    let request = MirrorRequest { project: &project.name, info, snapshot: &snapshot, history: project.config.sync.history, held: &member.sync };
    let connected = |provider| pool::connect(&run.ctx.paths, &provider, connection.id(), true).is_ok();
    let repair = || match stopped_state(connection.id()) {
        Some(state) => Err(CommandError::SandboxStopped { id: connection.id().to_owned(), state }.into()),
        None => Ok(target.answers() || target.repair_master() || provider::connect().is_ok_and(connected)),
    };
    let mode = match &run.serve {
        Some(serve) => RunMode::Serve { ready_port: serve.ready_port, desktop: serve.desktop },
        None => RunMode::Run { caller: run.record.caller.clone(), reconnect: Some(Reconnect { window: RECONNECT_WINDOW, repair: &repair }) },
    };
    let input = RunInput { command: &run.record.call.command, credentials, workspace: run.record.call.workspace.as_deref(), mode };
    let mut watch = Watch { stream: &mut run.stream, connection, serve: run.serve.as_ref(), probe, seen: Progress::default() };
    let mirrored = sync::run_command(&runner_host(target, member, Some(spec.clone()), dedicated), &request, &input, &mut watch, probe);
    let mut seen = watch.seen;
    seen.listening.iter().for_each(|port| drop(forward(target, ForwardAction::Cancel, *port)));

    let mirrored = mirrored?;
    let Timing { blocked, apply, steps } = seen.timing;
    let (began, phases) = (run.lapped, &mut run.record.phases);
    match (seen.synced, seen.started) {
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
    (run.record.steps, run.record.cpu_model, run.record.listening) = (mem::take(&mut seen.steps), seen.cpu_model.take(), mem::take(&mut seen.listening));
    (!seen.no_directory).ok_or_else(|| CommandError::NoDirectory { member: member.name.clone(), directory: run.record.caller.directory.clone().unwrap_or_default() })?;
    Ok((mirrored, seen))
}

fn forward(target: &Target, action: ForwardAction, port: u16) -> Result<(), TransferError> {
    let step = format!("the {action} of port {port}");
    let forward = Forward::new(Direction::Local, Bind::Address(Ipv4Addr::LOCALHOST.into()), port, port);
    let answer = transport::output(target.forward_command(action, &forward), &[], &step, Duration::MAX)?;
    answer.status.success().ok_or_else(|| TransferError::Ssh { step, status: answer.status, stderr: text(&answer.stderr) })
}
