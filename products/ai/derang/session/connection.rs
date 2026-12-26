use core::cmp::Ordering;
use core::net::{Ipv4Addr, SocketAddr};
use core::pin::pin;
use core::sync::atomic::AtomicU64;
use core::time::Duration;
use core::{future, mem};
use std::error::Report;
use std::io;
use std::process::Stdio;
use std::sync::{Arc, OnceLock, nonpoison};

use camino::Utf8Path;
use dap_types::messages::{Events, Message};
use dap_types::requests::{self, Request as _};
use dap_types::{
    AttachRequestArguments, Capabilities, ConfigurationDoneArguments, InitializeRequestArguments, InitializeRequestArgumentsPathFormat, LaunchRequestArguments, PauseArguments,
    StartDebuggingRequestArguments, StartDebuggingRequestArgumentsRequest, ThreadsArgument,
};
use futures::future::OptionFuture;
use futures::{FutureExt as _, TryFutureExt as _, TryStreamExt as _};
use itertools::Either;
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use rasm_mcp::report::Row;
use serde::Deserialize;
use serde_json::Value;
use tokio::io::{AsyncBufReadExt as _, AsyncRead, AsyncWrite, BufReader};
use tokio::net::{TcpStream, lookup_host};
use tokio::sync::watch;
use tokio::time;
use tokio_stream::wrappers::LinesStream;
use tokio_util::codec::FramedRead;
use tokio_util::sync::CancellationToken;
use tokio_util::task::TaskTracker;

use super::breakpoints::{self, BindingUpdate, Registry, Restart};
use super::output::Output;
use super::shutdown::{Ending, Released};
use super::{Core, Debuggee, GRACE, HANDSHAKE, NAME, Origin, Phase, Session, SessionId, Stage, State, StateWatch};
use crate::adapter::attach::{ProcessObservation, TargetProcess};
use crate::adapter::target::{AttachTarget, Start, Target};
use crate::adapter::{Language, Prepared, Transport};
use crate::dap::{Connection, Framing};
use crate::errors::{DerangError, Fault};
use crate::uxp::DeveloperTools;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Deserialize)]
struct ChildConfiguration {
    name: Option<String>,
    connect: Option<Connect>,
}

#[derive(Debug, Deserialize)]
struct Connect {
    host: Option<String>,
    port: u16,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SESSION_STARTUP]

impl Session {
    pub(crate) async fn open(
        id: SessionId,
        asked: Start<Target, Option<Language>>,
        caller: &Utf8Path,
        kept: Option<&Restart>,
        reference_ids: Arc<AtomicU64>,
        tracker: &TaskTracker,
        tools: &DeveloperTools,
    ) -> Result<(Self, Option<Row>), DerangError> {
        let process = match asked.target {
            Target::Attach(AttachTarget::Pid(pid)) => Some(TargetProcess::read(pid).await?),
            Target::Launch(_)
            | Target::Attach(AttachTarget::Address(_) | AttachTarget::Websocket(_) | AttachTarget::Uxp(_) | AttachTarget::Specifier(_) | AttachTarget::Wait(_) | AttachTarget::Core { .. }) => None,
        };
        let inferred = match asked.language {
            Some(language) => Some(language),
            None => asked.target.language(process.as_ref()).await?,
        };
        let (language, target) = match inferred {
            Some(language) => Ok((language, asked.target)),
            None => Err(Fault::Language { target: Box::new(asked.target) }),
        }?;
        let mut start = Start { language, target, ..asked };

        let registry = match kept {
            Some(before) => before.renew(language).await?,
            None => Registry::of(language, mem::take(&mut start.breakpoints), start.exceptions.take()).await?,
        };

        let spawned = TaskTracker::new();
        let quit = CancellationToken::new();
        let preparing = quit.clone().drop_guard();
        let (prepared, request) = match &start.target {
            Target::Launch(launch) => (launch.prepare(&start, caller, &registry.places().collect::<Vec<_>>()).await, StartDebuggingRequestArgumentsRequest::Launch),
            Target::Attach(attached) => (attached.prepare(&start, caller, process.as_ref(), tracker, &spawned, tools, &quit).await, StartDebuggingRequestArgumentsRequest::Attach),
        };
        let Prepared { adapter, transport, configuration, notice } = match prepared {
            Ok(prepared) => Ok(prepared),
            Err(error) => {
                quit.cancel();
                spawned.close();
                spawned.wait().await;
                Err(error)
            }
        }?;

        let by_pid = matches!(&start.target, Target::Attach(AttachTarget::Pid(_)));
        let listener = match &transport {
            Transport::Tcp(address) => by_pid.then_some(*address),
            Transport::Process { .. } => None,
        };
        let state = StateWatch { held: nonpoison::Mutex::new(State { registry, entry: start.stop_on_entry, output: Output::default(), .. }), changed: watch::Sender::new(()) };
        let attached = process.map(|process| process.observation);
        let core = Arc::new(Core {
            id,
            start,
            adapter,
            listener,
            attached,
            state,
            reference_ids,
            released: watch::Sender::new(None),
            ending: OnceLock::new(),
            closing: CancellationToken::new(),
            quit,
            spawned,
            tracker: tracker.clone(),
        });
        let supervised = core.clone();
        tracker.spawn(core.closing.clone().cancelled_owned().then(async move |()| {
            let ending = *supervised.ending.get_or_init(Ending::default);
            let released = Released::end(&supervised, ending).await;
            supervised.released.send_replace(Some(Arc::new(released)));
        }));
        let session = Self { core: core.clone(), _closing: Arc::new(core.closing.clone().drop_guard()) };
        drop(preparing.disarm());

        let connected = async {
            handshake(&core, connect(&core, transport).await?, request, configuration).await?;
            core.until(HANDSHAKE, |held| !matches!(held.phase, Phase::Starting)).await?;
            core.read(|held| match &held.phase {
                Phase::Failed(cause) => Err(cause.clone()),
                Phase::Starting | Phase::Running | Phase::Stopped(_) | Phase::Exited | Phase::Detached => Ok(()),
            })
        };
        let connected = time::timeout(HANDSHAKE, connected).await.map_err(|source| Arc::new(Fault::Handshake { limit: HANDSHAKE, source }.into())).flatten();
        match connected {
            Ok(()) => Ok((session, notice)),
            Err(cause) => {
                core.shift(|held| (!held.phase.ended()).then(|| Phase::Failed(cause.clone())));
                let outcome = core.release(Ending::Detach).await;
                let output = core.state.send_modify(|held| {
                    held.output.flush();
                    held.output.lines().map(|(_, line)| line.to_string()).collect()
                });
                Err(Fault::Unstarted { cause, output, outcome }.into())
            }
        }
    }
}

// --- [TRANSPORT]

async fn connect(session: &Arc<Core>, transport: Transport) -> Result<(usize, Connection), DerangError> {
    let name = transport.to_string();
    let reached = match transport {
        Transport::Tcp(address) => Either::Left(address),
        Transport::Process { invocation, server } => {
            let environment = &session.adapter.environment;
            let mut command = invocation.command(environment);
            command.stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::piped());
            let refused = |source: io::Error| Fault::Tool { invocation: Box::new(invocation.clone()), folder: environment.folder.clone(), source };
            let mut child = rasm_processes::Group::spawn(command, GRACE).map_err(refused)?;
            let (pipes, stderr) = (child.stdin().take().zip(child.stdout().take()), child.stderr().take());
            let (owner, adapter) = (session.clone(), Origin { label: Some("adapter".to_owned()), quiet: true, .. });
            let record_stderr = move |line: &str| owner.state.send_modify(|held| held.output.record(adapter.clone(), &format!("{line}\n")));
            let printing = OptionFuture::from(stderr.map(|stderr| rasm_processes::streams::lines(stderr, 65_536, record_stderr)));
            let (announcement, temporary) = server.unzip();
            let limit = announcement.map_or(GRACE, |_| Duration::ZERO);
            let reaped = child.reap(GRACE, session.quit.clone().cancelled_owned().map(move |()| limit), printing).map_ok(drop);
            session.tracker.spawn(session.spawned.track_future(async move {
                reaped.await.unwrap_or_else(|error| tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(error), "adapter unreaped"));
                drop(temporary);
            }));
            let (stdin, stdout) = pipes.ok_or_else(|| refused(io::ErrorKind::BrokenPipe.into()))?;
            match announcement {
                None => Either::Right((stdout, stdin)),
                Some(announcement) => {
                    drop(stdin);
                    let address = announce(session, stdout, announcement).await.map_err(refused)?;
                    Either::Left(address)
                }
            }
        }
    };
    match reached {
        Either::Left(address) => dial(session, address, name).await,
        Either::Right((stdout, stdin)) => listen(session, stdout, stdin, name),
    }
}

async fn announce(session: &Core, stdout: impl AsyncRead + Send + Unpin + 'static, announcement: &str) -> io::Result<SocketAddr> {
    let mut stdout = BufReader::new(stdout);
    let lines = LinesStream::new((&mut stdout).lines());
    let parsed = |line: String| future::ready(line.strip_prefix(announcement).map(str::parse::<SocketAddr>).transpose().map_err(io::Error::other));
    let found = time::timeout(HANDSHAKE, lines.try_filter_map(parsed).try_next()).await.map_err(io::Error::from)??;
    let address = found.ok_or(io::ErrorKind::UnexpectedEof)?;
    session.tracker.spawn(async move {
        tokio::io::copy(&mut stdout, &mut tokio::io::sink()).await.map_or_else(|error| tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(error), "adapter output unread"), drop);
    });
    session.state.send_modify(|held| held.announced = Some(address));
    Ok(address)
}

async fn dial(session: &Arc<Core>, address: SocketAddr, name: String) -> Result<(usize, Connection), DerangError> {
    let (reader, writer) = TcpStream::connect(address).await.map_err(|source| Fault::Connect { address, source })?.into_split();
    listen(session, reader, writer, name)
}

fn listen(session: &Arc<Core>, reader: impl AsyncRead + Send + 'static, writer: impl AsyncWrite + Send + 'static, name: String) -> Result<(usize, Connection), DerangError> {
    let (index, connection) = session.state.send_modify(|held| {
        (!held.phase.ended()).ok_or(DerangError::Detached)?;
        let connection = Connection::open(writer, &session.tracker);
        let index = held.debuggees.len();
        held.debuggees.push(Arc::new(Debuggee { name, connection: connection.clone(), capabilities: Capabilities::default(), edits: Arc::default(), .. }));
        Ok::<_, DerangError>((index, connection))
    })?;
    let dispatch = (session.clone(), connection.clone(), index);
    let received = FramedRead::new(reader, Framing::default()).try_fold(dispatch, async |(owner, answering, slot), frame| {
        match frame {
            Ok(message) => receive(&owner, &answering, slot, message).await,
            Err(undecoded) => tracing::warn!({ EXCEPTION_MESSAGE } = %Report::new(undecoded), "adapter message undecodable"),
        }
        Ok((owner, answering, slot))
    });
    let (supervisor, link) = (session.clone(), connection.clone());
    session.tracker.spawn(async move {
        let source = tokio::select! {
            closed = link.closed() => closed,
            read = received => read.err().map(Arc::new),
        };
        link.close(source.clone());
        let attached = matches!(supervisor.start.target, Target::Attach(_));
        supervisor.state.send_modify(|held| held.disconnected(index, attached, source));
        (index == 0).then_some(&supervisor.closing).into_iter().for_each(CancellationToken::cancel);
    });
    Ok((index, connection))
}

// --- [CONFIGURATION]

async fn handshake(session: &Core, (index, connection): (usize, Connection), request: StartDebuggingRequestArgumentsRequest, configuration: Value) -> Result<(), DerangError> {
    let initialize = InitializeRequestArguments {
        client_id: Some(NAME.to_owned()),
        client_name: Some(NAME.to_owned()),
        adapter_id: session.start.language.profile().kind.to_owned(),
        locale: None,
        lines_start_at1: Some(true),
        columns_start_at1: Some(true),
        path_format: Some(InitializeRequestArgumentsPathFormat::Path),
        supports_variable_type: Some(true),
        supports_variable_paging: Some(true),
        supports_run_in_terminal_request: Some(false),
        supports_memory_references: Some(false),
        supports_progress_reporting: Some(true),
        supports_invalidated_event: Some(true),
        supports_memory_event: Some(false),
        supports_args_can_be_interpreted_by_shell: Some(false),
        supports_start_debugging_request: Some(true),
        supports_ansistyling: Some(false),
    };
    let declared = connection.request::<requests::Initialize>(initialize).await?;
    session.update(index, |own| own.declare(|pending| declared.merge(pending)));

    let mut started = pin!(OptionFuture::from(Some(match request {
        StartDebuggingRequestArgumentsRequest::Launch => connection.begin::<requests::Launch>(LaunchRequestArguments { raw: configuration }).await?.left_future(),
        StartDebuggingRequestArgumentsRequest::Attach => {
            OptionFuture::from(session.attached.filter(|_| index == 0).map(ProcessObservation::current)).await.transpose()?;
            connection.begin::<requests::Attach>(AttachRequestArguments { raw: configuration }).await?.right_future()
        }
    })));
    let initialized = |held: &State| held.phase.ended() || held.debuggees.get(index).is_some_and(|own| own.stage >= Stage::Initialized || own.connection.is_closed());
    tokio::select! {
        answered = started.as_mut() => {
            answered.transpose()?;
            started.set(OptionFuture::default());
            session.until(HANDSHAKE, initialized).await?;
        }
        waited = session.until(Duration::MAX, initialized) => waited?,
    }

    let role = index.cmp(&session.first_program());
    let program = role != Ordering::Less;
    let stopped = |held: &State| held.phase.ended() || held.phase.focus(Some(index)).is_some();
    let configured = async {
        let configures = session.read(|held| {
            let ready = held.debuggees.get(index).ok_or(Fault::Program { index })?;
            program.then(|| held.registry.admits(ready, index)).transpose()?;
            Ok::<_, DerangError>(ready.capabilities.supports_configuration_done_request == Some(true))
        })?;
        OptionFuture::from(program.then(|| breakpoints::apply(session, index, BindingUpdate::Reconcile))).await.transpose()?;
        OptionFuture::from(configures.then(|| connection.request::<requests::ConfigurationDone>(ConfigurationDoneArguments {}))).await.transpose()?;
        session.update(index, |own| own.stage = Stage::Configured);
        started.await.transpose()?;
        let threads = match OptionFuture::from(program.then(|| connection.request::<requests::Threads>(ThreadsArgument {}))).await.transpose() {
            Err(DerangError::Fault(Fault::Refused { .. })) | Ok(None) => Ok(Vec::new()),
            Ok(Some(answer)) => Ok(answer.threads),
            Err(error) => Err(error),
        }?;
        session.update(index, |own| own.threads.extend(threads.iter().map(|thread| thread.id)));
        let stopping = role == Ordering::Equal && session.start.language.profile().pauses_on_attach && session.start.stop_on_entry && matches!(session.start.target, Target::Attach(_));
        let pausing = stopping && !session.read(stopped);
        let paused = pausing.then_some(async {
            let thread_id = session.debuggee(index, |own| own.thread(None))??;
            connection.request::<requests::Pause>(PauseArguments { thread_id }).await
        });
        OptionFuture::from(paused).await.transpose()?;
        OptionFuture::from(stopping.then(|| session.until(HANDSHAKE, stopped))).await.transpose()?;
        session.shift(|held| (program && matches!(held.phase, Phase::Starting)).then_some(Phase::Running));
        Ok(())
    };
    OptionFuture::from((!session.read(|held| held.phase.ended())).then_some(configured)).await.transpose().map(drop)
}

// --- [DISPATCH]

async fn receive(owner: &Arc<Core>, answering: &Connection, index: usize, message: Message) {
    match message {
        Message::Event(event) => {
            let terminated = matches!(*event, Events::Terminated(_));
            owner.state.send_modify(|held| held.heard(index, owner.first_program(), &owner.start.target, *event));
            match (terminated, index) {
                (true, 0) => owner.closing.cancel(),
                (true, _) => drop(owner.tracker.spawn(disconnect_child(answering.clone()))),
                (false, _) => (),
            }
        }
        Message::Request(asked) => reverse_request(owner, answering, asked).await,
        Message::Response(response) => answering.answer(response),
    }
}

async fn reverse_request(session: &Arc<Core>, connection: &Connection, asked: dap_types::messages::Request) {
    let started = asked.arguments.as_ref().filter(|_| asked.command == requests::StartDebugging::COMMAND).map(serde_path_to_error::deserialize::<_, StartDebuggingRequestArguments>);
    let (child, refusal) = match started {
        Some(Ok(request)) => (Some(request), None),
        Some(Err(undecoded)) => (None, Some(format!("undecodable: {}", Report::new(undecoded)))),
        None => (None, Some(format!("{NAME} answers no {}", asked.command))),
    };
    match connection.respond(&asked, refusal).await {
        Ok(()) => child.into_iter().for_each(|child| drop(session.tracker.spawn(adopt(session.clone(), child)))),
        Err(error) => tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(error), command = asked.command, "reverse request unanswered"),
    }
}

async fn adopt(session: Arc<Core>, StartDebuggingRequestArguments { configuration, request }: StartDebuggingRequestArguments) {
    let opening = async |document: &Value| {
        let ChildConfiguration { name, connect } = serde_path_to_error::deserialize(document).map_err(|source| Fault::Configuration { source })?;
        let address = match connect {
            Some(Connect { host: Some(host), port }) => lookup_host((host, port)).await?.next(),
            Some(Connect { host: None, port }) => Some((Ipv4Addr::LOCALHOST, port).into()),
            None => session.read(|held| held.announced),
        };
        dial(&session, address.ok_or(Fault::Unaddressed)?, name.unwrap_or_else(|| "child".to_owned())).await
    };
    let started = async {
        let deadline = time::Instant::now() + HANDSHAKE;
        let elapsed = |source| DerangError::from(Fault::Handshake { limit: HANDSHAKE, source });
        let (index, connection) = time::timeout_at(deadline, opening(&configuration)).await.map_err(elapsed)??;
        let configuring = handshake(&session, (index, connection.clone()), request, configuration);
        time::timeout_at(deadline, configuring).await.map_err(elapsed).flatten().inspect_err(|_| connection.close(None))
    };
    let failed = session.closing.run_until_cancelled(started).await.and_then(Result::err).map(Arc::new);
    let unreported = failed.filter(|cause| !session.shift(|held| matches!(held.phase, Phase::Starting).then(|| Phase::Failed(cause.clone()))));
    unreported.into_iter().for_each(|cause| session.note(format_args!("child failed: {}", Report::new(&cause))));
}

async fn disconnect_child(child: Connection) {
    match time::timeout(GRACE, child.disconnect(None, None)).await {
        Ok(Ok(())) => (),
        Ok(Err(error)) => tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(&error), "child disconnect failed"),
        Err(error) => tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(&error), "child disconnect timed out"),
    }
    child.close(None);
}
