use core::mem;
use core::time::Duration;
use std::io;
use std::time::{Instant, SystemTime};

use itertools::Itertools as _;
use rasm_boat::HostedPort;
use rasm_processes::stdio::is_file_or_pipe;
use rasm_worktrees::{Worktree, commit};

use super::forward::desktop_link;
use super::route::opens_with;
use super::session::Connection;
use super::{CommandError, env, shards};
use crate::base::member_warning;
use crate::cli::{Invocation, RunArgs, ServeArgs};
use crate::errors::{AppError, EXIT_TOOL_FAILURE, Failure};
use crate::output::Seconds;
use crate::pool::{OVERLOADED_PERCENT, Pool, Want, lease};
use crate::project::{Definition, Workspace};
use crate::runner::{Finished, RouteError, Spec};
use crate::runs::{self, Allocation, Call, End, Outcome, Phases, Record, Started};
use crate::state::{Lease, LeaseKind, ServiceSpec};
use crate::stream::Stream;
use crate::sync::{self, Caller, Held, RunCredentials, RunEnd, TokenSource};
use crate::transport::{TransferError, shell_quote};
use crate::{Context, system, telemetry};

// --- [MODULES] -------------------------------------------------------------------------

mod dispatch;
mod outcome;

// --- [VALUES] --------------------------------------------------------------------------

const EXIT_COPY_BACK: u8 = 122;

// --- [TYPES] ---------------------------------------------------------------------------

struct Run<'context> {
    ctx: &'context Context,
    stream: Stream,
    serve: Option<ServeArgs>,
    commit: Option<String>,
    exposed: Vec<HostedPort>,
    base_warning: Option<String>,
    began: Instant,
    lapped: Instant,
    record: Record,
}

struct Ran {
    mirrored: sync::Outcome<RunEnd>,
    outcome: Outcome,
    hand_back: Option<String>,
    info: Worktree,
    interrupted: Option<u8>,
}

impl Ran {
    const fn finished(&self) -> Option<&Finished> {
        match &self.mirrored.end {
            RunEnd::Done(finished) => Some(finished),
            RunEnd::Lost { .. } => None,
        }
    }
}

impl Run<'_> {
    const fn kind(&self) -> LeaseKind {
        match self.serve {
            Some(_) => LeaseKind::Serve,
            None => LeaseKind::Run,
        }
    }

    fn lap(&mut self) -> Duration {
        let now = Instant::now();
        now.duration_since(mem::replace(&mut self.lapped, now))
    }

    fn lapped(&mut self, phase: fn(&mut Phases) -> &mut Seconds) {
        let lap = self.lap();
        *phase(&mut self.record.phases) += lap;
    }

    fn perform(&mut self, invocation: Invocation<'_>, prepared: Option<(Workspace, Definition)>) -> Result<u8, AppError> {
        let ctx = self.ctx;
        let (workspace, definition) = prepared.unzip();
        let workspace = workspace.map_or_else(Workspace::current, Ok)?;
        let info = self.source(&workspace)?;
        let stated = match (&self.commit, definition) {
            (Some(_), _) => Definition::committed(&ctx.paths, &info),
            (None, Some(definition)) => Ok(definition),
            (None, None) => workspace.load_project(&ctx.paths),
        }?;
        match invocation {
            Invocation::Routed { words, .. } => self.record.call.command = stated.routed_command(words),
            Invocation::Sync | Invocation::Shell(_) | Invocation::Arguments(_) => {}
        }
        self.record.caller.beside = invocation.words().is_some_and(|words| stated.config.run.own.iter().any(|row| opens_with(words, row)));
        (self.record.call.project, self.record.call.workspace) = (Some(stated.name.clone()), Some(workspace.key()));
        self.stream.relocate(&stated.checkout, &workspace.root);
        self.serve.iter().for_each(|serve| serve.describe_bindings(&mut self.stream));

        let pool = Pool::of(ctx, workspace, stated)?;
        let Pool { project, store, .. } = &pool;
        let held = store.load()?;
        let own = held.working_member(&pool.workspace.key(), None);
        let want = match (&self.serve, &self.commit) {
            (None, None) => Want::Own,
            (None, Some(_)) => Want::Spare,
            (Some(_), _) => own.filter(|member| member.is_usable(system::now_ms())).map_or(Want::Own, |member| Want::Named(member.name.clone())),
        };
        let first = held.base.as_ref().filter(|_| own.is_none() && self.commit.is_none());
        let outdated = first.and_then(|base| base.definition_warning(&info, project));
        outdated.into_iter().for_each(|warning| self.stream.note(warning));
        self.lapped(|phases| &mut phases.load);
        let lease = Lease::new(self.kind(), &self.record.call.command);
        let lease = match self.record.caller.beside {
            true => lease.beside_others(),
            false => lease,
        };
        let opened = Connection::open(&pool, want, lease);
        let opening = self.lap();
        let waited = opened.as_ref().map_or(opening, |connection| connection.taken.waited);
        self.record.phases.waited += waited;
        self.record.phases.connect += opening.saturating_sub(waited);
        let mut connection = opened?;

        let spec = Spec::with_env(project, self.serve.iter().flat_map(ServeArgs::environment));
        let attempt = self.attempt(&spec, &mut connection);
        let Connection { taken, start, .. } = &connection;
        self.record.sandbox = Some(Allocation {
            member: taken.member.name.clone(),
            sandbox: connection.id().to_owned(),
            acquired: taken.acquired,
            warm: taken.warm,
            thread_mib_per_second: taken.member.thread_mib_per_second,
            slow_machine: project.settings.is_slow(taken.member.thread_mib_per_second),
            start: start.as_ref().map_or_default(Started::from),
        });
        let spent = match &attempt {
            Err(error) => match error.cause.as_ref() {
                Failure::Route(RouteError::Degraded { .. }) | Failure::Transfer(TransferError::PackRefused | TransferError::RunnerMissing) => Some(error.message()),
                Failure::Transfer(TransferError::Ssh { status, .. }) if status.code() != Some(255) => Some(error.message()),
                _ => None,
            },
            Ok(ran) if ran.outcome.resources.disk_free_bytes == Some(0) => Some("its disk held no free space after a command"),
            Ok(_) => None,
        };
        spent.into_iter().for_each(|reason| {
            lease::mark_broken(store, connection.id(), reason).unwrap_or_else(|error| self.stream.note(format_args!("could not record that the sandbox serves no later command: {error}")));
        });

        let (ended, sync) = match attempt {
            Ok(ran) => {
                let (status, sync) = self.ended(&connection, ran);
                (Ok(status), sync)
            }
            Err(error) => (Err(error), None),
        };
        let is_prepared = self.record.end.as_ref().is_some_and(|end| end.outcome.prep_seconds.is_some());
        let rerun = self.record.steps.values().any(|step| step.why.is_some()).then(|| project.step_digests(&pool.workspace.root, "HEAD").ok());
        let is_serving = !project.config.service.is_empty();
        connection.finish(|member| {
            member.commands += 1;
            member.service_spec = is_serving.then(|| ServiceSpec { hash: spec.hash.to_string(), checkout: spec.checkout.to_string() });
            member.steps = rerun.unwrap_or_else(|| member.steps.take()).filter(|_| is_prepared);
            sync.into_iter().for_each(|sync| member.sync = sync);
            member.cpu_steal_percent = self.record.end.as_ref().and_then(|end| end.outcome.cpu_steal_percent).or(member.cpu_steal_percent);
        });
        ended
    }

    fn attempt(&mut self, spec: &Spec, connection: &mut Connection<'_>) -> Result<Ran, AppError> {
        let (ctx, Pool { workspace, project, .. }) = (self.ctx, connection.pool);
        let info = self.source(workspace)?;
        self.record.commit = self.commit.is_some().then(|| info.head.clone());
        let (member, pool) = (&connection.taken.member, connection.pool.store.load()?);
        self.base_warning = member_warning(member, pool.base_chosen.as_deref());
        let renewed = env::renewed(ctx, &project.name, project.config.sandbox.environment.as_deref(), &pool, member);
        renewed.into_iter().for_each(|note| self.stream.note(format_args!("{}: {note}", member.name)));

        let source = project.run_token_source();
        let credentials = RunCredentials::gather(&workspace.root, source, project.passed_env());
        let lacks_token = source != TokenSource::None && credentials.github_token.is_none();
        lacks_token.then(|| self.stream.note("[run] github_token is on but no GitHub token was found (set GH_TOKEN or run `gh auth login`); the command runs without one"));
        self.record.passed_env = credentials.passed.iter().map(|(variable, _)| variable.clone()).collect();
        self.record.git_identity = Some(credentials.has_identity());
        self.record.github_token = Some(credentials.github_token.is_some());
        self.exposed = self.serve.as_ref().map(|serve| serve.exposed(ctx, member)).transpose()?.unwrap_or_default();
        self.exposed.iter().for_each(|HostedPort { port, url }| self.stream.note(format_args!("port {port} is open at {url}")));
        self.serve.as_ref().filter(|serve| serve.desktop).map(|_| desktop_link(member, connection.id())).transpose()?;
        dispatch::drive(self, info, spec, &credentials, connection)
    }

    fn ended(&mut self, connection: &Connection<'_>, ran: Ran) -> (u8, Option<Held>) {
        let status = ran.finished().map(|finished| finished.exit_code);
        let copy_back = outcome::copied_back(self, connection, &ran);
        let brought = super::fetch::bring_back(&connection.taken.target, &self.record.caller.paths);
        brought.err().into_iter().for_each(|error| self.stream.note(format_args!("warning: could not bring back a path the arguments named: {error}")));
        let unapplied = status == Some(0) && copy_back.unapplied(self.commit.is_some());
        let own = status.map_or(EXIT_TOOL_FAILURE, |code| u8::try_from(code.max(0)).unwrap_or(u8::MAX));
        let exit = ran.interrupted.or(unapplied.then_some(EXIT_COPY_BACK)).unwrap_or(own);
        let overloaded = ran.outcome.cpu_steal_percent.filter(|percent| *percent >= OVERLOADED_PERCENT);
        overloaded.into_iter().for_each(|percent| self.stream.note(format_args!("boat host was overloaded ({percent}% CPU steal). Timing-sensitive failures may be caused by host contention.")));
        outcome::report(self, &connection.taken.member, &ran, exit, &copy_back);
        let Ran { mirrored: sync::Outcome { pack_bytes, pack_route, sync, .. }, outcome, hand_back, .. } = ran;
        self.record.exit_code = status;
        self.record.end = Some(End { outcome, pack_bytes, pack_route, copy_back: copy_back.status(), hand_back });
        (exit, status.map(|_| sync).filter(|sync| *sync != connection.taken.member.sync))
    }

    fn source(&self, workspace: &Workspace) -> Result<Worktree, AppError> {
        let info = Worktree::read(&workspace.root)?;
        match self.commit.as_deref() {
            None => Ok(info),
            Some(rev) => commit(&info.root, rev).ok().flatten().map(|head| info.at_commit(head)).ok_or_else(|| CommandError::NoCommit(rev.to_owned()).into()),
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn run(ctx: &Context, args: &RunArgs) -> Result<u8, AppError> {
    let invocation = args.line.invocation();
    let words = invocation.words();
    let prepared = words.and_then(|_| {
        let workspace = Workspace::current().ok()?;
        let project = workspace.load_project(&ctx.paths).ok()?;
        Some((workspace, project))
    });
    let shards = words.zip(prepared.as_ref()).and_then(|(words, (workspace, project))| {
        let split = shards::of(ctx, workspace, project, words)?;
        let tail = match invocation {
            Invocation::Routed { literal, .. } if !literal.is_empty() => 1 + literal.len(),
            _ => 0,
        };
        Some((std::env::args_os().count() - words.len() - tail + split.length, split))
    });
    match (shards, invocation, &args.commit) {
        (Some((at, split)), ..) => shards::run(ctx, at, &split),
        (None, Invocation::Sync, None) => super::sync::run(ctx),
        _ => Ok(execute(ctx, args, None, Caller { input: is_file_or_pipe(io::stdin()).unwrap_or_default(), ..Caller::default() }, prepared).0),
    }
}

pub(crate) fn execute(ctx: &Context, args: &RunArgs, serve: Option<ServeArgs>, caller: Caller, prepared: Option<(Workspace, Definition)>) -> (u8, Record) {
    let (started, began) = (SystemTime::now(), Instant::now());
    let invocation = args.line.invocation();
    let (stream, commit, record) = (Stream::new(ctx.out.json), args.commit.clone(), Record { at: runs::rfc3339(system::now_ms()), caller, ..Record::default() });
    let mut run = Run { ctx, stream, serve, commit, exposed: Vec::new(), base_warning: None, began, lapped: began, record };
    run.record.call = Call { kind: run.kind().into_str(), command: command_line(invocation), ..Call::default() };
    let status = run.perform(invocation, prepared).unwrap_or_else(|error| {
        run.stream.error(&error);
        run.record.error = Some(error.code());
        EXIT_TOOL_FAILURE
    });
    (run.record.repeats, run.record.seconds) = (run.record.count_repeats(&ctx.paths), Seconds::since(began));
    runs::append(&ctx.paths, &run.record).unwrap_or_else(|error| run.stream.note(format_args!("warning: could not record the run: {error}")));
    telemetry::emit_run(&run.record, started);
    (status, run.record)
}

fn command_line(invocation: Invocation<'_>) -> String {
    match invocation {
        Invocation::Sync => String::new(),
        Invocation::Shell(line) => line.to_owned(),
        Invocation::Routed { words, literal: [] } => words.join(" "),
        Invocation::Arguments(arguments) | Invocation::Routed { literal: arguments, .. } => arguments.iter().map(|word| shell_quote(word)).join(" "),
    }
}
