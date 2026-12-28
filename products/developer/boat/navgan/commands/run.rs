use core::mem;
use core::time::Duration;
use std::collections::BTreeMap;
use std::ffi::OsStr;
use std::io;
use std::path::PathBuf;

use camino::Utf8Path;
use itertools::Itertools as _;
use jiff::Timestamp;
use rasm_boat::access::HostedPort;
use rasm_processes::stdio::is_file_or_pipe;
use tokio::time::Instant;

use super::forward::desktop_link;
use super::route::opens_with;
use super::session::Connection;
use super::{env, shards};
use crate::base::member_warning;
use crate::cli::{Invocation, RunArgs, ServeArgs};
use crate::errors::{AppError, EXIT_TOOL_FAILURE};
use crate::output::Seconds;
use crate::pool::{OVERLOADED_PERCENT, Pool, Want, lease};
use crate::project::{Definition, Workspace};
use crate::runner::{Finished, Spec};
use crate::runs::{self, Allocation, Call, End, Execution, Outcome, Phases, Record, RecordKind, Started, Timing};
use crate::state::{Lease, LeaseKind, ServiceSpec};
use crate::stream::Stream;
use crate::sync::{self, Caller, MirrorState, RunCredentials};
use crate::transport::{TransferError, shell_quote};
use crate::{Context, system, telemetry};

// --- [MODULES] -------------------------------------------------------------------------

mod dispatch;
mod outcome;

// --- [TYPES] ---------------------------------------------------------------------------

struct Run<'context> {
    ctx: &'context Context,
    stream: Stream,
    serve: Option<ServeArgs>,
    exposed: Vec<HostedPort>,
    base_warning: Option<String>,
    began: Instant,
    lapped: Instant,
    launched: Option<Instant>,
    record: Record,
}

struct Ran {
    external: BTreeMap<PathBuf, outcome::CopyBack>,
    mirrored: sync::Outcome<Option<Finished>>,
    outcome: Outcome,
    interrupted: Option<u8>,
}

impl Run<'_> {
    fn lap(&mut self) -> Duration {
        let now = Instant::now();
        now.duration_since(mem::replace(&mut self.lapped, now))
    }

    fn lapped(&mut self, phase: fn(&mut Phases) -> &mut Seconds) {
        let lap = self.lap();
        *phase(&mut self.record.execution.phases) += lap;
    }

    fn perform(&mut self, kind: LeaseKind, invocation: &Invocation<'_>, initial: Result<(Workspace, Definition), AppError>) -> Result<u8, AppError> {
        let ctx = self.ctx;
        let (workspace, stated) = initial?;
        workspace.head()?;
        self.record.commit = workspace.commit.map(|commit| commit.to_string());
        self.record.caller.directory = workspace
            .directory
            .as_deref()
            .map(|path| Utf8Path::from_path(path).map(ToString::to_string).ok_or_else(|| TransferError::io("decoding the checkout-relative working directory")(io::ErrorKind::InvalidData.into())))
            .transpose()?;
        let caller = &mut self.record.caller;
        caller.beside = caller.scratch.is_none() && invocation.words().is_some_and(|words| stated.config.run.own.iter().any(|row| opens_with(words.iter().map(OsStr::new), row)));
        let call = &mut self.record.execution.call;
        (call.project, call.workspace) = (Some(stated.name.clone()), Some(workspace.key()));
        self.stream.relocate(&stated.checkout, &workspace.worktree.root);
        self.serve
            .iter()
            .flat_map(ServeArgs::bindings)
            .filter(|forward| !forward.is_loopback())
            .for_each(|forward| self.stream.note(format_args!("{}: listens on {}, which other machines may reach", crate::transport::forwarding(forward), forward.bind)));

        let pool = Pool::of(ctx, workspace, stated)?;
        let Pool { project, store, .. } = &pool;
        let held = store.load()?;
        let own = self.record.execution.call.workspace.as_deref().and_then(|key| held.working_member(key, None));
        let want = match (&self.serve, &self.record.commit) {
            (None, None) => Want::Own,
            (None, Some(_)) => Want::Spare,
            (Some(_), _) => own.filter(|member| member.is_usable(system::now_ms()) && member.serves(&pool.requirements)).map_or(Want::Own, |member| Want::Named(member.name.clone())),
        };
        held.base
            .as_ref()
            .filter(|_| own.is_none() && self.record.commit.is_none())
            .map(|base| base.definition_warning(&pool.workspace, project))
            .transpose()?
            .flatten()
            .into_iter()
            .for_each(|warning| self.stream.note(warning));
        self.lapped(|phases| &mut phases.load);
        let lease = Lease { shared: self.record.caller.beside, ..Lease::new(kind, &self.record.execution.call.command) };
        let opened = Connection::open(&pool, want, lease);
        let opening = self.lap();
        let waited = opened.as_ref().map_or(opening, |connection| connection.taken.waited);
        self.record.execution.phases.waited += waited;
        self.record.execution.phases.connect += opening.saturating_sub(waited);
        let mut connection = opened?;

        let spec = Spec::with_env(&project.config, self.serve.iter().flat_map(ServeArgs::environment));
        let attempt = self.attempt(spec.as_ref(), &mut connection);
        let Connection { taken, start, .. } = &connection;
        let id = taken.target.alias();
        self.record.execution.sandbox = Some(Allocation {
            member: taken.member.name.clone(),
            sandbox: id.to_owned(),
            acquired: taken.acquired,
            warm: taken.warm,
            thread_mib_per_second: taken.member.thread_mib_per_second,
            slow_machine: project.settings.is_slow(taken.member.thread_mib_per_second),
            start: start.as_ref().map_or_default(Started::from),
        });
        let spent = attempt.as_ref().map_or_else(
            |error| match error.cause.try_as_transfer_ref()? {
                TransferError::DegradedTimeout { .. } | TransferError::PackRefused | TransferError::RunnerMissing => Some(error.message()),
                TransferError::Ssh { status, .. } => (status.code() != Some(255)).then(|| error.message()),
                TransferError::StepTimeout { .. }
                | TransferError::Io { .. }
                | TransferError::PortInUse { .. }
                | TransferError::Connection
                | TransferError::Incomplete { .. }
                | TransferError::NoResult { .. }
                | TransferError::Cleanup { .. }
                | TransferError::CommandLost => None,
            },
            |ran| (ran.outcome.resources.disk_free_bytes == Some(0)).then_some("its disk held no free space after a command"),
        );
        spent.into_iter().for_each(|reason| {
            lease::mark_broken(store, id, reason).unwrap_or_else(|error| self.stream.note(format_args!("could not record that the sandbox serves no later command: {error}")));
        });

        let (ended, sync) = attempt.map(|ran| self.ended(&connection, ran)).map_or_else(|error| (Err(error), None), |(status, sync)| (Ok(status), sync));
        let outcome = self.record.end.as_ref().map(|end| &end.outcome);
        let prepared = self.launched.is_some() && outcome.is_none_or(|end| end.failed_step.is_none());
        let changed = self.record.execution.steps.values().any(|step| step.why.is_some());
        let refresh = prepared && project.config.has_preparation() && (changed || taken.member.steps.is_none() && !self.record.caller.beside);
        let steps = refresh.then(|| match project.step_digests(&pool.workspace, self.record.tree?) {
            Ok(digests) => Some(digests),
            Err(error) => {
                self.stream.note(format_args!("could not record preparation steps: {error}"));
                None
            }
        });
        connection.finish(|member| {
            member.service_spec = spec.as_ref().filter(|_| !project.config.service.is_empty()).map(|spec| ServiceSpec { hash: spec.hash.clone(), checkout: project.checkout.clone() });
            member.steps = steps.unwrap_or_else(|| member.steps.take()).filter(|_| prepared);
            sync.into_iter().for_each(|sync| member.sync = sync);
            member.cpu_steal_percent = outcome.and_then(|end| end.cpu_steal_percent).or(member.cpu_steal_percent);
        });
        ended
    }

    fn attempt(&mut self, spec: Option<&Spec>, connection: &mut Connection<'_>) -> Result<Ran, AppError> {
        let Pool { workspace, project, .. } = connection.pool;
        let (member, pool) = (&connection.taken.member, connection.pool.store.load()?);
        self.base_warning = member_warning(member, pool.base_chosen.as_deref());
        let renewed = env::renewed(connection, &pool);
        renewed.into_iter().for_each(|note| self.stream.note(format_args!("{}: {note}", member.name)));

        let credentials = RunCredentials::gather(&workspace.worktree, &project.config.run, project.passed_env());
        let lacks_token = project.config.run.github_token && credentials.github_token.is_none();
        lacks_token.then(|| self.stream.note("[run] github_token is on but no GitHub token was found (set GH_TOKEN or run `gh auth login`); the command runs without one"));
        self.record.passed_env = credentials.passed.iter().map(|(variable, _)| variable.clone()).collect();
        self.record.execution.git_identity = Some(credentials.has_identity());
        self.record.execution.github_token = Some(credentials.github_token.is_some());
        self.exposed = self.serve.as_ref().map(|serve| serve.exposed(connection)).transpose()?.unwrap_or_default();
        self.exposed.iter().for_each(|HostedPort { port, url }| self.stream.note(format_args!("port {port} is open at {url}")));
        self.serve.as_ref().filter(|serve| serve.desktop).map(|_| desktop_link(connection)).transpose()?;
        dispatch::drive(self, spec, &credentials, connection)
    }

    fn ended(&mut self, connection: &Connection<'_>, ran: Ran) -> (u8, Option<MirrorState>) {
        let status = ran.mirrored.end.as_ref().map(|finished| finished.exit_code);
        let copy_back = outcome::copied_back(self, connection, &ran);
        let result = ran.external.values().find(|change| change.unapplied(false)).unwrap_or_else(|| match &copy_back {
            outcome::CopyBack::None => ran.external.values().next().unwrap_or(&copy_back),
            outcome::CopyBack::Returned { .. } | outcome::CopyBack::Failed { .. } => &copy_back,
        });
        let unapplied = status == Some(0) && result.unapplied(self.record.commit.is_some());
        let own = status.map_or(EXIT_TOOL_FAILURE, i32::saturating_cast);
        let exit = ran.interrupted.or(unapplied.then_some(122)).unwrap_or(own);
        let overloaded = ran.outcome.cpu_steal_percent.filter(|&percent| percent >= OVERLOADED_PERCENT);
        overloaded.into_iter().for_each(|percent| self.stream.note(format_args!("boat host was overloaded ({percent}% CPU steal). Timing-sensitive failures may be caused by host contention.")));
        self.record.exit_code = status;
        outcome::report(self, &connection.taken.member, &ran, exit, &copy_back);
        let Ran { mirrored: sync::Outcome { pack_bytes, pack_route, sync, .. }, outcome, .. } = ran;
        self.record.end = Some(End { outcome, pack_bytes, pack_route, copy_back: result.status() });
        (exit, status.map(|_| sync).filter(|sync| *sync != connection.taken.member.sync))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn run(ctx: &Context, args: RunArgs) -> Result<u8, AppError> {
    match args.line.invocation() {
        Invocation::Sync => super::sync::run(ctx, args.commit.as_deref()),
        invocation @ (Invocation::Arguments(_) | Invocation::Routed(_) | Invocation::Shell(_)) => {
            let input = is_file_or_pipe(io::stdin()).map_err(TransferError::io("reading standard input"))?;
            let revision = args.commit.as_deref().or((args.scratch.is_some() && !args.working_tree).then_some("HEAD"));
            let prepared = Workspace::open(&ctx.paths, revision);
            let sharding = prepared
                .as_ref()
                .ok()
                .zip(invocation.words().filter(|_| !input && args.scratch.is_none()))
                .and_then(|((workspace, project), words)| shards::of(ctx, workspace, project, words, || render(&invocation, Some(project))));
            match sharding {
                Some(split) => shards::run(ctx, &split),
                None => Ok(execute(ctx, &invocation, None, Caller { scratch: args.scratch, input, ..Caller::default() }, prepared).0),
            }
        }
    }
}

fn render(invocation: &Invocation<'_>, project: Option<&Definition>) -> String {
    match (invocation, project) {
        (Invocation::Sync, _) => String::new(),
        (Invocation::Shell(line), _) => (*line).to_owned(),
        (Invocation::Routed(words), Some(project)) => project.routed_command(words),
        (other @ (Invocation::Routed(_) | Invocation::Arguments(_)), _) => other.words().into_iter().flatten().map(|word| shell_quote(word)).join(" "),
    }
}

pub(super) fn execute(ctx: &Context, invocation: &Invocation<'_>, serve: Option<ServeArgs>, caller: Caller, prepared: Result<(Workspace, Definition), AppError>) -> (u8, Record) {
    let (started, began) = (Timestamp::now(), Instant::now());
    let (lease_kind, kind) = serve.as_ref().map_or((LeaseKind::Run, RecordKind::Run), |_| (LeaseKind::Serve, RecordKind::Serve));
    let command = render(invocation, prepared.as_ref().ok().filter(|_| caller.scratch.is_none()).map(|(_, project)| project));
    let execution = Execution { call: Call { kind, command, ..Call::default() }, ..Execution::default() };
    let record = Record { timing: Timing { started, elapsed: Duration::ZERO }, execution, caller, ..Record::default() };
    let mut run = Run { ctx, stream: Stream::new(ctx.out.is_json()), serve, exposed: Vec::new(), base_warning: None, began, lapped: began, launched: None, record };
    let status = run.perform(lease_kind, invocation, prepared).unwrap_or_else(|error| {
        run.stream.error(&error);
        run.record.error = Some(error.code());
        EXIT_TOOL_FAILURE
    });
    run.record.repeats = match run.record.count_repeats(&ctx.paths) {
        Ok(repeats) => repeats,
        Err(error) => {
            run.stream.note(format_args!("could not read the run history: {error}"));
            None
        }
    };
    run.record.timing.elapsed = began.elapsed();
    runs::append(&ctx.paths, &run.record).unwrap_or_else(|error| run.stream.note(format_args!("warning: could not record the run: {error}")));
    telemetry::emit_run(&run.record, run.launched.is_some());
    (status, run.record)
}
