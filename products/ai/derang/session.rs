use core::net::SocketAddr;
use core::time::Duration;
use std::collections::{BTreeMap, VecDeque};
use std::process::Stdio;
use std::sync::Arc;
use std::sync::nonpoison::Mutex;

use camino::{Utf8Path, Utf8PathBuf};
use itertools::Itertools as _;
use nix::sys::signal::{Signal, kill};
use nix::unistd::Pid;
use process_wrap::tokio::ChildWrapper;
use schemars::JsonSchema;
use serde::Deserialize;
use serde_json::{Value, json};
use tokio::io::{AsyncBufReadExt as _, AsyncRead, BufReader};
use tokio::net::TcpStream;
use tokio::process::Command;
use tokio::sync::{mpsc, watch};
use tokio::time;
use tokio_util::sync::{CancellationToken, DropGuard};
use tokio_util::task::TaskTracker;

use crate::DerangError;
use crate::adapter::{Adapter, Language, Liveness, Transport, liveness_of};
use crate::dap::{Connection, Notice};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, Deserialize, JsonSchema, derive_more::Display)]
#[serde(rename_all = "snake_case")]
#[display(rename_all = "snake_case")]
pub(crate) enum Action {
    Continue,
    Next,
    StepIn,
    StepOut,
    Pause,
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const KEPT_LINES: usize = 4000;
const SHOWN_LINES: usize = 40;
const FRAMES: i64 = 20;
const LOCALS: usize = 60;
const HANDSHAKE: Duration = Duration::from_secs(60);
const SETTLE: Duration = Duration::from_secs(3);
const QUIT: Duration = Duration::from_secs(3);
const SETTLED: Duration = Duration::from_millis(200);
const MANAGED: [&str; 2] = ["libcoreclr", "libmonosgen"];

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub(crate) enum Phase {
    Starting,
    Running,
    Stopped(Stop),
    Exited { code: Option<i64> },
    Failed { cause: String },
}

#[derive(Debug, Clone)]
pub(crate) struct Stop {
    pub(crate) target: usize,
    pub(crate) reason: String,
    pub(crate) thread: Option<i64>,
    pub(crate) description: Option<String>,
    pub(crate) text: Option<String>,
    pub(crate) sequence: u64,
}

#[derive(Debug, Clone, Deserialize, JsonSchema)]
pub(crate) struct Spec {
    #[schemars(with = "String", description = "Absolute source path")]
    pub(crate) file: Utf8PathBuf,
    #[schemars(description = "1-based line; omit when statement names the line")]
    pub(crate) line: Option<u32>,
    #[schemars(description = "Text of the line to stop on, or a distinctive part of it, matched against the file as it is now")]
    pub(crate) statement: Option<String>,
    #[schemars(description = "With statement: the occurrence nearest this line wins when the text occurs more than once")]
    pub(crate) near: Option<u32>,
    pub(crate) condition: Option<String>,
    #[schemars(description = "Stop on this hit count, in the adapter's syntax (\"3\", \">=5\")")]
    pub(crate) hit: Option<String>,
    #[schemars(description = "Logpoint: print this message, {expression} interpolated, in place of stopping")]
    pub(crate) log: Option<String>,
}

#[derive(Debug, Clone, Deserialize, JsonSchema)]
pub(crate) struct FunctionSpec {
    pub(crate) name: String,
    pub(crate) condition: Option<String>,
    pub(crate) hit: Option<String>,
}

#[derive(Debug, Clone)]
pub(crate) struct Placed {
    pub(crate) file: Utf8PathBuf,
    pub(crate) line: u32,
    pub(crate) condition: Option<String>,
    pub(crate) hit: Option<String>,
    pub(crate) log: Option<String>,
    pub(crate) verified: bool,
    pub(crate) bound_line: Option<i64>,
    pub(crate) message: Option<String>,
    pub(crate) hits: u64,
    ids: Vec<i64>,
}

#[derive(Debug, Clone, Default)]
pub(crate) struct Registry {
    pub(crate) lines: Vec<Placed>,
    pub(crate) functions: Vec<FunctionSpec>,
    pub(crate) exceptions: Vec<String>,
}

#[derive(Debug, Clone)]
pub(crate) struct Frame {
    pub(crate) index: usize,
    pub(crate) id: i64,
    pub(crate) name: String,
    pub(crate) file: Option<String>,
    pub(crate) line: i64,
    pub(crate) external: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Variable {
    pub(crate) name: String,
    pub(crate) value: String,
    pub(crate) kind: Option<String>,
    pub(crate) reference: i64,
}

#[derive(Debug, Clone)]
pub(crate) struct Change {
    pub(crate) before: Option<String>,
    pub(crate) after: Option<String>,
}

#[derive(Debug, Clone)]
pub(crate) struct Snapshot {
    pub(crate) phase: Phase,
    pub(crate) frames: Vec<Frame>,
    pub(crate) locals: Option<Vec<Variable>>,
    pub(crate) changed: Option<BTreeMap<String, Change>>,
    pub(crate) exception: Option<String>,
    pub(crate) output: Vec<String>,
    pub(crate) children: Vec<String>,
    pub(crate) unbound: Vec<Placed>,
    pub(crate) unhit: Vec<Placed>,
}

#[derive(Debug, Clone)]
pub(crate) struct Scope {
    pub(crate) name: String,
    pub(crate) reference: i64,
    pub(crate) variables: Option<Vec<Variable>>,
}

#[derive(Debug, Clone)]
pub(crate) enum Reading {
    Frame { frames: Vec<Frame>, chosen: usize, scopes: Vec<Scope> },
    Children { variables: Vec<Variable> },
}

#[derive(Debug, Clone)]
pub(crate) struct Evaluated {
    pub(crate) result: String,
    pub(crate) kind: Option<String>,
    pub(crate) reference: i64,
    pub(crate) printed: Vec<String>,
}

#[derive(Debug, Clone)]
pub(crate) struct Printed {
    pub(crate) lines: Vec<String>,
    pub(crate) next: u64,
    pub(crate) dropped: bool,
}

#[derive(Debug, Clone)]
pub(crate) struct Released {
    pub(crate) pid: Option<u32>,
    pub(crate) liveness: Option<Liveness>,
    pub(crate) resumed: bool,
    pub(crate) terminated: bool,
}

#[derive(Debug, Default)]
struct Output {
    lines: VecDeque<(u64, String)>,
    next: u64,
    reported: u64,
    partial: BTreeMap<String, String>,
}

#[derive(Debug)]
struct Link {
    connection: Connection,
    capabilities: Mutex<Value>,
    name: String,
    initialized: watch::Sender<bool>,
}

#[derive(Debug, Default)]
struct Previous {
    frame: Option<(String, Option<String>)>,
    locals: Vec<Variable>,
}

#[derive(Debug)]
struct Core {
    adapter: Adapter,
    attached: bool,
    links: Mutex<Vec<Arc<Link>>>,
    phase: watch::Sender<Phase>,
    stops: Mutex<u64>,
    registry: Mutex<Registry>,
    output: Mutex<Output>,
    pid: Mutex<Option<u32>>,
    exit: Mutex<Option<i64>>,
    previous: Mutex<Previous>,
    process: Mutex<Option<Box<dyn ChildWrapper>>>,
    address: Mutex<Option<SocketAddr>>,
    tracker: TaskTracker,
    released: Mutex<Option<Released>>,
}

// --- [SERVICES] ------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub(crate) struct Session {
    core: Arc<Core>,
    _closing: Arc<DropGuard>,
}

impl Session {
    pub(crate) async fn open(adapter: Adapter, request: Request, configuration: Value, registry: Registry, tracker: &TaskTracker) -> Result<Self, DerangError> {
        let attached = matches!(request, Request::Attach { .. });
        let core = Arc::new(Core {
            adapter,
            attached,
            links: Mutex::default(),
            phase: watch::Sender::new(Phase::Starting),
            stops: Mutex::new(0),
            registry: Mutex::new(registry),
            output: Mutex::default(),
            pid: Mutex::new(match request {
                Request::Attach { pid } => pid,
                Request::Launch => None,
            }),
            exit: Mutex::default(),
            previous: Mutex::default(),
            process: Mutex::default(),
            address: Mutex::default(),
            tracker: tracker.clone(),
            released: Mutex::default(),
        });
        let closing = CancellationToken::new();
        let (supervised, watched) = (Arc::clone(&core), closing.clone());
        tracker.spawn(async move {
            watched.cancelled().await;
            release(&supervised, false).await;
        });
        let session = Self { core: Arc::clone(&core), _closing: Arc::new(closing.drop_guard()) };
        let started = async {
            let link = connect(&core).await?;
            handshake(&core, &link, request.command(), configuration).await
        };
        match started.await {
            Ok(()) => Ok(session),
            Err(error) => {
                core.phase.send_replace(Phase::Failed { cause: error.to_string() });
                Err(error)
            }
        }
    }

    #[must_use]
    pub(crate) fn language(&self) -> Language { self.core.adapter.language }

    #[must_use]
    pub(crate) fn phase(&self) -> Phase { self.core.phase.borrow().clone() }

    #[must_use]
    pub(crate) fn stops(&self) -> u64 { self.core.stops.with_mut(|held| *held) }

    #[must_use]
    pub(crate) fn filters(&self) -> Vec<String> { self.link(0).map_or_default(|link| declared_filters(&link)) }

    pub(crate) fn live(&self) -> Result<(), DerangError> {
        match &*self.core.phase.borrow() {
            Phase::Failed { cause } => Err(DerangError::Failed { cause: cause.clone() }),
            Phase::Exited { code } => Err(DerangError::Ended { code: *code }),
            Phase::Starting | Phase::Running | Phase::Stopped(_) => self.core.released.with_mut(|held| held.is_none()).then_some(()).ok_or(DerangError::Released),
        }
    }

    pub(crate) async fn settle(&self, limit: Duration) -> Snapshot {
        let mut phases = self.core.phase.subscribe();
        drop(time::timeout(limit, phases.wait_for(|phase| !matches!(phase, Phase::Running | Phase::Starting))).await);
        self.snapshot().await
    }

    pub(crate) async fn wait_for_next(&self, after: u64, limit: Duration) -> Snapshot {
        let mut phases = self.core.phase.subscribe();
        let next = |phase: &Phase| match phase {
            Phase::Stopped(stop) => stop.sequence > after,
            Phase::Exited { .. } | Phase::Failed { .. } => true,
            Phase::Running | Phase::Starting => false,
        };
        drop(time::timeout(limit, phases.wait_for(next)).await);
        self.snapshot().await
    }

    pub(crate) async fn after_attach(&self) -> Result<(), DerangError> {
        let pid = self.core.pid.get_cloned();
        let native = matches!(self.language(), Language::Cpp | Language::Rust | Language::Swift);
        match pid {
            Some(pid) if native && hosts_managed_runtime(pid).await => self.evaluate("process handle SIGUSR1 --pass true --stop false --notify false", None, true, Some(0)).await.map(drop),
            Some(_) | None => Ok(()),
        }
    }

    pub(crate) async fn snapshot(&self) -> Snapshot {
        let phase = self.phase();
        let output = self.core.output.with_mut(|output| {
            let fresh = output.lines.iter().filter(|(index, _)| *index >= output.reported).map(|(_, line)| line.clone()).collect_vec();
            output.reported = output.next;
            fresh.into_iter().rev().take(SHOWN_LINES).rev().collect_vec()
        });
        let children = self.core.links.with_mut(|links| links.iter().skip(1).map(|link| link.name.clone()).collect_vec());
        let (unbound, unhit) = match &phase {
            Phase::Exited { .. } => self.core.registry.with_mut(|registry| {
                let listed = registry.lines.iter().filter(|placed| placed.log.is_none());
                let (bound, unbound): (Vec<_>, Vec<_>) = listed.cloned().partition(|placed| placed.verified);
                (unbound, bound.into_iter().filter(|placed| placed.hits == 0).collect_vec())
            }),
            Phase::Starting | Phase::Running | Phase::Stopped(_) | Phase::Failed { .. } => (Vec::new(), Vec::new()),
        };
        let base = Snapshot { phase: phase.clone(), frames: Vec::new(), locals: None, changed: None, exception: None, output, children, unbound, unhit };
        match phase {
            Phase::Stopped(stop) => self.stopped(base, &stop).await,
            Phase::Starting | Phase::Running | Phase::Exited { .. } | Phase::Failed { .. } => base,
        }
    }

    async fn stopped(&self, base: Snapshot, stop: &Stop) -> Snapshot {
        let Some(link) = self.link(stop.target) else { return base };
        let frames = frames(&link, stop.thread).await.unwrap_or_default();
        let locals = match frames.first() {
            Some(frame) => locals(&link, frame.id).await.unwrap_or_default(),
            None => Vec::new(),
        };
        let exception = match (stop.reason.as_str(), stop.thread, flag(&link, "supportsExceptionInfoRequest")) {
            ("exception", Some(thread), true) => link
                .connection
                .request::<Value>("exceptionInfo", json!({ "threadId": thread }))
                .await
                .ok()
                .map(|body| [text(&body, "exceptionId"), text(&body, "description"), body.get("details").and_then(|details| text(details, "message"))].into_iter().flatten().join(": ")),
            _ => None,
        };
        let key = frames.first().map(|frame| (frame.name.clone(), frame.file.clone()));
        let (whole, changed) = self.core.previous.with_mut(|previous| {
            let same = key.is_some() && previous.frame == key;
            let changed = same.then(|| difference(&previous.locals, &locals));
            previous.frame.clone_from(&key);
            previous.locals.clone_from(&locals);
            ((!same).then(|| locals.clone()), changed)
        });
        Snapshot { frames, locals: whole, changed, exception, ..base }
    }

    fn link(&self, target: usize) -> Option<Arc<Link>> { self.core.links.with_mut(|links| links.get(target).cloned()) }

    fn current(&self, target: Option<usize>) -> Result<(Arc<Link>, Option<i64>), DerangError> {
        let stopped = match self.phase() {
            Phase::Stopped(stop) => Some(stop),
            Phase::Starting | Phase::Running | Phase::Exited { .. } | Phase::Failed { .. } => None,
        };
        let index = target.or_else(|| stopped.as_ref().map(|stop| stop.target)).unwrap_or_default();
        let link = self.link(index).ok_or(DerangError::NoTarget { target: index })?;
        Ok((link, stopped.filter(|stop| stop.target == index).and_then(|stop| stop.thread)))
    }

    pub(crate) async fn breakpoints(&self, change: Edit) -> Result<Registry, DerangError> {
        self.live()?;
        let link = self.link(0).ok_or(DerangError::NoTarget { target: 0 })?;
        let Edit { add, remove, functions, exceptions, clear } = change;
        let added = add.into_iter().map(|spec| resolve(spec, Some(&link))).collect::<Result<Vec<_>, _>>()?;
        functions.iter().flatten().try_for_each(|function| check_function(function, &link))?;
        check_exceptions(exceptions.as_deref().unwrap_or_default(), &declared_filters(&link))?;
        let touched = self.core.registry.with_mut(|registry| {
            let before = registry.files();
            if clear {
                *registry = Registry::default();
            }
            registry.lines.retain(|placed| !remove.contains(&(placed.file.clone(), placed.line)));
            for placed in added {
                registry.lines.retain(|held| (&held.file, held.line) != (&placed.file, placed.line));
                registry.lines.push(placed);
            }
            registry.functions = functions.unwrap_or_else(|| registry.functions.clone());
            registry.exceptions = exceptions.unwrap_or_else(|| registry.exceptions.clone());
            before.into_iter().chain(registry.files()).unique().collect_vec()
        });
        let links = self.core.links.get_cloned();
        for each in links {
            apply(&self.core, &each, &touched).await?;
        }
        Ok(self.core.registry.get_cloned())
    }

    pub(crate) async fn control(&self, action: Action, thread: Option<i64>, target: Option<usize>) -> Result<u64, DerangError> {
        self.live()?;
        let after = self.stops();
        let (link, stopped) = self.current(target)?;
        let thread = match thread.or(stopped) {
            Some(thread) => thread,
            None => first_thread(&link).await?,
        };
        link.connection.request::<Value>(action.command(), json!({ "threadId": thread })).await?;
        if !matches!(action, Action::Pause) {
            self.core.phase.send_if_modified(|phase| match phase {
                Phase::Stopped(_) => {
                    *phase = Phase::Running;
                    true
                }
                Phase::Starting | Phase::Running | Phase::Exited { .. } | Phase::Failed { .. } => false,
            });
        }
        Ok(after)
    }

    pub(crate) async fn pause(&self, thread: Option<i64>, target: Option<usize>) -> Result<Snapshot, DerangError> {
        let after = self.control(Action::Pause, thread, target).await?;
        let snapshot = self.wait_for_next(after, SETTLE).await;
        match &snapshot.phase {
            Phase::Stopped(stop) if stop.sequence > after => match snapshot.frames.first() {
                Some(frame) if !frame.external => Ok(snapshot),
                Some(_) | None => Err(DerangError::NoProgramFrame),
            },
            Phase::Stopped(_) | Phase::Starting | Phase::Running => Err(DerangError::PauseIgnored { waited: SETTLE }),
            Phase::Exited { code } => Err(DerangError::Ended { code: *code }),
            Phase::Failed { cause } => Err(DerangError::Failed { cause: cause.clone() }),
        }
    }

    pub(crate) async fn read(&self, reference: Option<i64>, frame: Option<usize>, page: (Option<i64>, Option<i64>), target: Option<usize>) -> Result<Reading, DerangError> {
        self.live()?;
        let (link, thread) = self.current(target)?;
        if let Some(reference) = reference {
            let body = link.connection.request::<Value>("variables", json!({ "variablesReference": reference, "start": page.0, "count": page.1 })).await?;
            return Ok(Reading::Children { variables: variables(&body) });
        }
        let frames = frames(&link, thread).await?;
        let chosen = frame.unwrap_or_default();
        let id = frames.get(chosen).map(|held| held.id).ok_or(DerangError::NoFrame { index: chosen })?;
        let body = link.connection.request::<Value>("scopes", json!({ "frameId": id })).await?;
        let mut scopes = Vec::new();
        for scope in body.get("scopes").and_then(Value::as_array).into_iter().flatten() {
            let held = scope.get("variablesReference").and_then(Value::as_i64).unwrap_or_default();
            let deferred = scope.get("expensive").and_then(Value::as_bool).unwrap_or_default()
                || text(scope, "presentationHint").as_deref() == Some("registers")
                || text(scope, "name").is_some_and(|name| name.eq_ignore_ascii_case("registers"));
            let listed = match (deferred, held) {
                (false, 1..) => link.connection.request::<Value>("variables", json!({ "variablesReference": held })).await.ok().map(|answer| variables(&answer)),
                _ => None,
            };
            scopes.push(Scope { name: text(scope, "name").unwrap_or_default(), reference: held, variables: listed });
        }
        Ok(Reading::Frame { frames, chosen, scopes })
    }

    pub(crate) async fn evaluate(&self, expression: &str, frame: Option<usize>, command: bool, target: Option<usize>) -> Result<Evaluated, DerangError> {
        self.live()?;
        let (link, thread) = self.current(target)?;
        let frame_id = match (frame, thread) {
            (Some(index), _) => frames(&link, thread).await?.get(index).map(|chosen| chosen.id),
            (None, Some(_)) => frames(&link, thread).await?.first().map(|chosen| chosen.id),
            (None, None) => None,
        };
        let (expression, context) = if command { (format!("{}{expression}", self.core.adapter.command_prefix()), "repl") } else { (expression.to_owned(), "watch") };
        let mark = self.core.output.with_mut(|output| output.next);
        let body = link.connection.request::<Value>("evaluate", json!({ "expression": expression, "frameId": frame_id, "context": context })).await?;
        let printed = self.core.output.with_mut(|output| output.lines.iter().filter(|(index, _)| *index >= mark).map(|(_, line)| line.clone()).collect_vec());
        Ok(Evaluated { result: text(&body, "result").unwrap_or_default(), kind: text(&body, "type"), reference: body.get("variablesReference").and_then(Value::as_i64).unwrap_or_default(), printed })
    }

    pub(crate) async fn assign(&self, name: &str, value: &str, reference: Option<i64>, frame: Option<usize>, target: Option<usize>) -> Result<Evaluated, DerangError> {
        self.live()?;
        let (link, thread) = self.current(target)?;
        let body = match (reference, flag(&link, "supportsSetVariable"), flag(&link, "supportsSetExpression")) {
            (Some(reference), true, _) => link.connection.request::<Value>("setVariable", json!({ "variablesReference": reference, "name": name, "value": value })).await?,
            (_, _, true) => {
                let frame_id = frames(&link, thread).await?.get(frame.unwrap_or_default()).map(|chosen| chosen.id);
                link.connection.request::<Value>("setExpression", json!({ "expression": name, "value": value, "frameId": frame_id })).await?
            }
            (_, _, false) => return Err(DerangError::Unsupported { capability: "setVariable or setExpression", language: self.language() }),
        };
        Ok(Evaluated {
            result: text(&body, "value").unwrap_or_default(),
            kind: text(&body, "type"),
            reference: body.get("variablesReference").and_then(Value::as_i64).unwrap_or_default(),
            printed: Vec::new(),
        })
    }

    #[must_use]
    pub(crate) fn output(&self, since: u64) -> Printed {
        self.core.output.with_mut(|output| Printed {
            lines: output.lines.iter().filter(|(index, _)| *index >= since).map(|(_, line)| line.clone()).collect(),
            next: output.next,
            dropped: output.lines.front().is_some_and(|(first, _)| *first > since),
        })
    }

    pub(crate) async fn release(&self, terminate: bool) -> Released { release(&self.core, terminate).await }
}

#[derive(Debug, Clone, Copy)]
pub(crate) enum Request {
    Launch,
    Attach { pid: Option<u32> },
}

impl Request {
    const fn command(self) -> &'static str {
        match self {
            Self::Launch => "launch",
            Self::Attach { .. } => "attach",
        }
    }
}

#[derive(Debug, Clone, Default)]
pub(crate) struct Edit {
    pub(crate) add: Vec<Spec>,
    pub(crate) remove: Vec<(Utf8PathBuf, u32)>,
    pub(crate) functions: Option<Vec<FunctionSpec>>,
    pub(crate) exceptions: Option<Vec<String>>,
    pub(crate) clear: bool,
}

impl Action {
    const fn command(self) -> &'static str {
        match self {
            Self::Continue => "continue",
            Self::Next => "next",
            Self::StepIn => "stepIn",
            Self::StepOut => "stepOut",
            Self::Pause => "pause",
        }
    }
}

impl Registry {
    pub(crate) fn of(specs: Vec<Spec>, functions: Vec<FunctionSpec>, exceptions: Vec<String>) -> Result<Self, DerangError> {
        let lines = specs.into_iter().map(|spec| resolve(spec, None)).collect::<Result<Vec<_>, _>>()?;
        Ok(Self { lines, functions, exceptions })
    }

    #[must_use]
    pub(crate) fn files(&self) -> Vec<Utf8PathBuf> { self.lines.iter().map(|placed| placed.file.clone()).unique().collect() }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

async fn connect(core: &Arc<Core>) -> Result<Arc<Link>, DerangError> {
    let adapter = &core.adapter;
    let (connection, notices) = match (&adapter.transport, &adapter.program) {
        (Transport::Direct(address), _) => dial(*address, &core.tracker).await?,
        (Transport::Stdio | Transport::Announced, Some(program)) => {
            let mut command = Command::new(program);
            command.args(&adapter.arguments).current_dir(&adapter.environment.folder).env_clear().envs(&adapter.environment.variables);
            command.stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::piped());
            let spawned = |detail: String| DerangError::Spawn { program: program.clone(), detail };
            let mut child = rasm_process::grouped(command, QUIT).spawn().map_err(|source| spawned(source.to_string()))?;
            let (stdin, stdout, stderr) = (child.stdin().take(), child.stdout().take(), child.stderr().take());
            if let Some(stderr) = stderr {
                drain(core, stderr);
            }
            core.process.with_mut(|held| *held = Some(child));
            match (&adapter.transport, stdout, stdin) {
                (Transport::Stdio, Some(stdout), Some(stdin)) => Connection::open(stdout, stdin, &core.tracker),
                (Transport::Announced, Some(stdout), Some(_)) => {
                    let address = announced(stdout, &core.tracker).await.ok_or_else(|| spawned("no listening address printed".to_owned()))?;
                    core.address.with_mut(|held| *held = Some(address));
                    dial(address, &core.tracker).await?
                }
                (Transport::Stdio | Transport::Announced | Transport::Direct(_), _, _) => return Err(spawned("pipes did not open".to_owned())),
            }
        }
        (Transport::Stdio | Transport::Announced, None) => return Err(DerangError::Unstated { what: "an adapter program" }),
    };
    Ok(listen(core, connection, notices, "root".to_owned()))
}

async fn dial(address: SocketAddr, tracker: &TaskTracker) -> Result<(Connection, mpsc::UnboundedReceiver<Notice>), DerangError> {
    let stream = TcpStream::connect(address).await.map_err(|source| DerangError::Connect { address, detail: source.to_string() })?;
    let (reader, writer) = stream.into_split();
    Ok(Connection::open(reader, writer, tracker))
}

async fn announced(stdout: impl AsyncRead + Send + Unpin + 'static, tracker: &TaskTracker) -> Option<SocketAddr> {
    let mut lines = BufReader::new(stdout).lines();
    let searched = time::timeout(HANDSHAKE, async {
        while let Ok(Some(line)) = lines.next_line().await {
            if let Some(address) = line.split_whitespace().filter_map(|word| word.parse::<SocketAddr>().ok()).next_back() {
                return Some(address);
            }
        }
        None
    });
    let found = searched.await.ok().flatten();
    tracker.spawn(async move { while let Ok(Some(_)) = lines.next_line().await {} });
    found
}

fn listen(core: &Arc<Core>, connection: Connection, mut notices: mpsc::UnboundedReceiver<Notice>, name: String) -> Arc<Link> {
    let link = Arc::new(Link { connection, capabilities: Mutex::new(Value::Null), name, initialized: watch::Sender::new(false) });
    let index = core.links.with_mut(|links| {
        links.push(Arc::clone(&link));
        links.len().saturating_sub(1)
    });
    let (watched, owner) = (Arc::clone(&link), Arc::clone(core));
    core.tracker.spawn(async move {
        while let Some(notice) = notices.recv().await {
            match notice {
                Notice::Event { event, body } => on_event(&owner, &watched, index, &event, &body),
                Notice::Request { seq, command, arguments } => on_request(&owner, &watched, seq, &command, &arguments),
                Notice::Closed { cause } => {
                    closed(&owner, index, &cause);
                    break;
                }
            }
        }
    });
    link
}

fn drain(core: &Arc<Core>, stderr: impl AsyncRead + Send + Unpin + 'static) {
    let owner = Arc::clone(core);
    core.tracker.spawn(async move {
        let mut lines = BufReader::new(stderr).lines();
        while let Ok(Some(line)) = lines.next_line().await {
            record(&owner, "adapter", &line);
        }
    });
}

fn closed(core: &Core, index: usize, cause: &str) {
    if index > 0 {
        return;
    }
    core.phase.send_if_modified(|phase| match phase {
        Phase::Exited { .. } | Phase::Failed { .. } => false,
        Phase::Starting | Phase::Running | Phase::Stopped(_) => {
            *phase = Phase::Failed { cause: format!("adapter closed: {cause}") };
            true
        }
    });
}

fn on_event(core: &Arc<Core>, link: &Link, index: usize, event: &str, body: &Value) {
    match event {
        "initialized" => drop(link.initialized.send_replace(true)),
        "stopped" => {
            let sequence = core.stops.with_mut(|held| {
                *held = held.saturating_add(1);
                *held
            });
            let hit = body.get("hitBreakpointIds").and_then(Value::as_array).map_or_default(|ids| ids.iter().filter_map(Value::as_i64).collect_vec());
            core.registry.with_mut(|registry| registry.lines.iter_mut().filter(|placed| placed.ids.iter().any(|id| hit.contains(id))).for_each(|placed| placed.hits = placed.hits.saturating_add(1)));
            let stop = Stop {
                target: index,
                reason: text(body, "reason").unwrap_or_default(),
                thread: body.get("threadId").and_then(Value::as_i64),
                description: text(body, "description"),
                text: text(body, "text"),
                sequence,
            };
            core.phase.send_replace(Phase::Stopped(stop));
        }
        "continued" => drop(core.phase.send_if_modified(|phase| match phase {
            Phase::Stopped(stop) if stop.target == index => {
                *phase = Phase::Running;
                true
            }
            Phase::Stopped(_) | Phase::Starting | Phase::Running | Phase::Exited { .. } | Phase::Failed { .. } => false,
        })),
        "exited" => core.exit.with_mut(|held| *held = body.get("exitCode").and_then(Value::as_i64)),
        "terminated" if index == 0 => drop(core.phase.send_replace(Phase::Exited { code: core.exit.with_mut(|held| *held) })),
        "output" => {
            let category = text(body, "category").unwrap_or_else(|| "console".to_owned());
            if category != "telemetry" {
                collect(core, &category, &text(body, "output").unwrap_or_default());
            }
        }
        "breakpoint" => {
            let changed = body.get("breakpoint").cloned().unwrap_or_default();
            let id = changed.get("id").and_then(Value::as_i64);
            core.registry.with_mut(|registry| {
                registry.lines.iter_mut().filter(|placed| id.is_some_and(|id| placed.ids.contains(&id))).for_each(|placed| {
                    placed.verified = changed.get("verified").and_then(Value::as_bool).unwrap_or(placed.verified);
                    placed.bound_line = changed.get("line").and_then(Value::as_i64).or(placed.bound_line);
                    placed.message = text(&changed, "message").or_else(|| placed.message.take());
                });
            });
        }
        "process" if index == 0 => {
            let pid = body.get("systemProcessId").and_then(Value::as_u64).and_then(|pid| u32::try_from(pid).ok());
            core.pid.with_mut(|held| *held = held.or(pid));
        }
        "debugpyAttach" => spawn_child(core, body.clone(), "attach"),
        _ => {}
    }
}

fn on_request(core: &Arc<Core>, link: &Link, seq: i64, command: &str, arguments: &Value) {
    match command {
        "startDebugging" => {
            link.connection.respond(seq, command, &Ok(Value::Null));
            let request = text(arguments, "request").unwrap_or_else(|| "launch".to_owned());
            spawn_child(core, arguments.get("configuration").cloned().unwrap_or_default(), &request);
        }
        "runInTerminal" => link.connection.respond(seq, command, &Err("derang runs programs on the adapter's console".to_owned())),
        _ => link.connection.respond(seq, command, &Err(format!("derang does not answer {command}"))),
    }
}

fn spawn_child(core: &Arc<Core>, configuration: Value, request: &str) {
    let (owner, request) = (Arc::clone(core), request.to_owned());
    core.tracker.spawn(async move {
        if let Err(error) = child(&owner, configuration, &request).await {
            record(&owner, "derang", &format!("child session failed: {error}"));
        }
    });
}

async fn child(core: &Arc<Core>, configuration: Value, request: &str) -> Result<(), DerangError> {
    let connect = configuration.get("connect");
    let address = match (connect, core.address.with_mut(|held| *held)) {
        (Some(connect), _) => {
            let host = text(connect, "host").unwrap_or_else(|| "127.0.0.1".to_owned());
            let port = connect.get("port").and_then(Value::as_u64).unwrap_or_default();
            format!("{host}:{port}").parse::<SocketAddr>().map_err(|_| DerangError::Unstated { what: "a child address that parses" })?
        }
        (None, Some(address)) => address,
        (None, None) => return Err(DerangError::Unstated { what: "a child address" }),
    };
    let (connection, notices) = dial(address, &core.tracker).await?;
    let name = text(&configuration, "name").unwrap_or_else(|| format!("child at {address}"));
    let link = listen(core, connection, notices, name);
    handshake(core, &link, request, configuration).await
}

async fn handshake(core: &Arc<Core>, link: &Link, request: &str, configuration: Value) -> Result<(), DerangError> {
    let initialize = json!({
        "clientID": "derang", "clientName": "derang", "adapterID": core.adapter.adapter_id(), "pathFormat": "path", "linesStartAt1": true, "columnsStartAt1": true,
        "supportsVariableType": true, "supportsVariablePaging": true, "supportsRunInTerminalRequest": false, "supportsStartDebuggingRequest": true,
        "supportsMemoryReferences": true, "supportsProgressReporting": false, "supportsInvalidatedEvent": false, "locale": "en",
    });
    let capabilities = within(HANDSHAKE, "initialize", link.connection.request::<Value>("initialize", initialize)).await??;
    link.capabilities.with_mut(|held| *held = capabilities);
    let registry = core.registry.get_cloned();
    registry.lines.iter().try_for_each(|placed| needs(link, placed.condition.is_some(), placed.hit.is_some(), placed.log.is_some()))?;
    registry.functions.iter().try_for_each(|function| check_function(function, link))?;
    check_exceptions(&registry.exceptions, &declared_filters(link))?;
    let mut answered = link.connection.send(request, configuration);
    let mut initialized = link.initialized.subscribe();
    let early = tokio::select! {
        ready = time::timeout(HANDSHAKE, initialized.wait_for(|ready| *ready)) => {
            ready.map_err(|_| DerangError::Timeout { step: "initialized", waited: HANDSHAKE })?.map_err(|_| DerangError::Closed)?;
            None
        }
        reply = &mut answered => Some(reply.map_err(|_| DerangError::Closed)??),
    };
    if early.is_some() {
        within(HANDSHAKE, "initialized", initialized.wait_for(|ready| *ready)).await?.map_err(|_| DerangError::Closed)?;
    }
    apply(core, link, &registry.files()).await?;
    if flag(link, "supportsConfigurationDoneRequest") {
        link.connection.request::<Value>("configurationDone", json!({})).await?;
    }
    if early.is_none() {
        within(HANDSHAKE, "launch or attach", answered).await?.map_err(|_| DerangError::Closed)??;
    }
    core.phase.send_if_modified(|phase| match phase {
        Phase::Starting => {
            *phase = Phase::Running;
            true
        }
        Phase::Running | Phase::Stopped(_) | Phase::Exited { .. } | Phase::Failed { .. } => false,
    });
    Ok(())
}

async fn within<F>(limit: Duration, step: &'static str, future: F) -> Result<F::Output, DerangError>
where F: Future {
    time::timeout(limit, future).await.map_err(|_| DerangError::Timeout { step, waited: limit })
}

async fn apply(core: &Core, link: &Link, files: &[Utf8PathBuf]) -> Result<(), DerangError> {
    for file in files {
        let placed = core.registry.with_mut(|registry| registry.lines.iter().filter(|placed| &placed.file == file).cloned().collect_vec());
        let breakpoints = placed.iter().map(|placed| json!({ "line": placed.line, "condition": placed.condition, "hitCondition": placed.hit, "logMessage": placed.log })).collect_vec();
        let source = json!({ "path": file.as_str(), "name": file.file_name() });
        let body = link.connection.request::<Value>("setBreakpoints", json!({ "source": source, "breakpoints": breakpoints, "sourceModified": false })).await?;
        let answered = body.get("breakpoints").and_then(Value::as_array).cloned().unwrap_or_default();
        core.registry.with_mut(|registry| {
            registry.lines.iter_mut().filter(|held| &held.file == file).zip(&answered).for_each(|(held, answer)| {
                held.verified = held.verified || answer.get("verified").and_then(Value::as_bool).unwrap_or_default();
                held.bound_line = answer.get("line").and_then(Value::as_i64).or(held.bound_line);
                held.message = text(answer, "message").or_else(|| held.message.take());
                held.ids.extend(answer.get("id").and_then(Value::as_i64));
            });
        });
    }
    let (functions, exceptions) = core.registry.with_mut(|registry| (registry.functions.clone(), registry.exceptions.clone()));
    if flag(link, "supportsFunctionBreakpoints") {
        let breakpoints = functions.iter().map(|function| json!({ "name": function.name, "condition": function.condition, "hitCondition": function.hit })).collect_vec();
        link.connection.request::<Value>("setFunctionBreakpoints", json!({ "breakpoints": breakpoints })).await?;
    }
    if !declared_filters(link).is_empty() {
        link.connection.request::<Value>("setExceptionBreakpoints", json!({ "filters": exceptions })).await?;
    }
    Ok(())
}

async fn first_thread(link: &Link) -> Result<i64, DerangError> {
    let body = link.connection.request::<Value>("threads", json!({})).await?;
    body.get("threads").and_then(Value::as_array).and_then(|threads| threads.first()).and_then(|thread| thread.get("id")).and_then(Value::as_i64).ok_or(DerangError::NoThread)
}

async fn frames(link: &Link, thread: Option<i64>) -> Result<Vec<Frame>, DerangError> {
    let thread = match thread {
        Some(thread) => thread,
        None => first_thread(link).await?,
    };
    let body = link.connection.request::<Value>("stackTrace", json!({ "threadId": thread, "startFrame": 0, "levels": FRAMES })).await?;
    let listed = body.get("stackFrames").and_then(Value::as_array).cloned().unwrap_or_default();
    Ok(listed
        .iter()
        .enumerate()
        .map(|(index, frame)| {
            let source = frame.get("source");
            let file = source.and_then(|source| text(source, "path"));
            let hint = source.and_then(|source| text(source, "presentationHint"));
            let internal = source.and_then(|source| text(source, "origin")).is_some_and(|origin| origin.contains("internal"));
            let external = file.is_none() || hint.as_deref() == Some("deemphasize") || internal;
            Frame {
                index,
                id: frame.get("id").and_then(Value::as_i64).unwrap_or_default(),
                name: text(frame, "name").unwrap_or_default(),
                file,
                line: frame.get("line").and_then(Value::as_i64).unwrap_or_default(),
                external,
            }
        })
        .collect())
}

async fn locals(link: &Link, frame: i64) -> Result<Vec<Variable>, DerangError> {
    let scopes = link.connection.request::<Value>("scopes", json!({ "frameId": frame })).await?;
    let cheap = scopes.get("scopes").and_then(Value::as_array).and_then(|scopes| scopes.iter().find(|scope| !scope.get("expensive").and_then(Value::as_bool).unwrap_or_default()));
    match cheap.and_then(|scope| scope.get("variablesReference")).and_then(Value::as_i64) {
        Some(reference @ 1..) => {
            let body = link.connection.request::<Value>("variables", json!({ "variablesReference": reference })).await?;
            Ok(variables(&body).into_iter().take(LOCALS).collect())
        }
        Some(_) | None => Ok(Vec::new()),
    }
}

fn variables(body: &Value) -> Vec<Variable> {
    body.get("variables")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .map(|variable| Variable {
            name: text(variable, "name").unwrap_or_default(),
            value: text(variable, "value").unwrap_or_default(),
            kind: text(variable, "type").filter(|kind| !kind.is_empty()),
            reference: variable.get("variablesReference").and_then(Value::as_i64).unwrap_or_default(),
        })
        .collect()
}

fn difference(before: &[Variable], after: &[Variable]) -> BTreeMap<String, Change> {
    let earlier = before.iter().map(|variable| (variable.name.as_str(), variable.value.as_str())).collect::<BTreeMap<_, _>>();
    let later = after.iter().map(|variable| (variable.name.as_str(), variable.value.as_str())).collect::<BTreeMap<_, _>>();
    earlier
        .keys()
        .chain(later.keys())
        .unique()
        .filter_map(|name| match (earlier.get(name), later.get(name)) {
            (Some(held), Some(now)) if held == now => None,
            (held, now) => Some(((*name).to_owned(), Change { before: held.map(|value| (*value).to_owned()), after: now.map(|value| (*value).to_owned()) })),
        })
        .collect()
}

fn resolve(spec: Spec, declaring: Option<&Link>) -> Result<Placed, DerangError> {
    let Spec { file, line: given, statement, near, condition, hit, log } = spec;
    if let Some(declared) = declaring {
        needs(declared, condition.is_some(), hit.is_some(), log.is_some())?;
    }
    let line = match (given, statement) {
        (Some(number), None) => number,
        (_, Some(text)) => anchor(&file, &text, near.or(given))?,
        (None, None) => return Err(DerangError::Unstated { what: "line or statement" }),
    };
    Ok(Placed { file, line, condition, hit, log, verified: false, bound_line: None, message: None, hits: 0, ids: Vec::new() })
}

fn needs(link: &Link, condition: bool, hit: bool, log: bool) -> Result<(), DerangError> {
    [(condition, "supportsConditionalBreakpoints"), (hit, "supportsHitConditionalBreakpoints"), (log, "supportsLogPoints")]
        .into_iter()
        .find(|(asked, capability)| *asked && !flag(link, capability))
        .map_or(Ok(()), |(_, capability)| Err(DerangError::Refused { capability }))
}

fn anchor(file: &Utf8Path, statement: &str, near: Option<u32>) -> Result<u32, DerangError> {
    let source = fs_err::read_to_string(file).map_err(|source| DerangError::Source { file: file.to_owned(), detail: source.to_string() })?;
    let wanted = statement.trim();
    let numbered = (1_u32..).zip(source.lines().map(str::trim)).collect_vec();
    let exact = numbered.iter().filter(|(_, line)| *line == wanted).map(|(number, _)| *number).collect_vec();
    let found = if exact.is_empty() { numbered.iter().filter(|(_, line)| line.contains(wanted)).map(|(number, _)| *number).collect_vec() } else { exact };
    match (found.as_slice(), near) {
        ([only], _) => Ok(*only),
        ([first, ..], Some(near)) => Ok(found.iter().copied().min_by_key(|line| line.abs_diff(near)).unwrap_or(*first)),
        ([], _) | ([_, _, ..], None) => Err(DerangError::Statement { file: file.to_owned(), statement: wanted.to_owned(), lines: found }),
    }
}

fn check_function(function: &FunctionSpec, link: &Link) -> Result<(), DerangError> {
    [(true, "supportsFunctionBreakpoints"), (function.condition.is_some(), "supportsConditionalBreakpoints"), (function.hit.is_some(), "supportsHitConditionalBreakpoints")]
        .into_iter()
        .find(|(asked, capability)| *asked && !flag(link, capability))
        .map_or(Ok(()), |(_, capability)| Err(DerangError::Refused { capability }))
}

fn check_exceptions(filters: &[String], declared: &[String]) -> Result<(), DerangError> {
    let unknown = filters.iter().filter(|filter| !declared.contains(filter)).cloned().collect_vec();
    if unknown.is_empty() { Ok(()) } else { Err(DerangError::Filters { unknown, declared: declared.to_vec() }) }
}

fn declared_filters(link: &Link) -> Vec<String> {
    link.capabilities.with_mut(|capabilities| capabilities.get("exceptionBreakpointFilters").and_then(Value::as_array).into_iter().flatten().filter_map(|filter| text(filter, "filter")).collect())
}

async fn release(core: &Core, terminate: bool) -> Released {
    if let Some(released) = core.released.get_cloned() {
        return released;
    }
    let ends = terminate || !core.attached;
    let ended = matches!(&*core.phase.borrow(), Phase::Exited { .. } | Phase::Failed { .. });
    if !ended {
        let links = core.links.get_cloned();
        let files = core.registry.with_mut(|registry| registry.files());
        for link in links.iter().rev() {
            for file in &files {
                drop(link.connection.request::<Value>("setBreakpoints", json!({ "source": { "path": file.as_str() }, "breakpoints": [] })).await);
            }
            if flag(link, "supportsFunctionBreakpoints") {
                drop(link.connection.request::<Value>("setFunctionBreakpoints", json!({ "breakpoints": [] })).await);
            }
            if !declared_filters(link).is_empty() {
                drop(link.connection.request::<Value>("setExceptionBreakpoints", json!({ "filters": [] })).await);
            }
            if !ends && matches!(&*core.phase.borrow(), Phase::Stopped(_)) {
                drop(link.connection.request::<Value>("continue", json!({ "threadId": 0 })).await);
            }
            drop(time::timeout(QUIT, link.connection.request::<Value>("disconnect", json!({ "terminateDebuggee": ends, "suspendDebuggee": false, "restart": false }))).await);
        }
    }
    let adapter = core.process.with_mut(Option::take);
    if let Some(mut child) = adapter
        && time::timeout(QUIT, child.wait()).await.is_err()
    {
        drop(child.start_kill());
        drop(child.wait().await);
    }
    time::sleep(SETTLED).await;
    let pid = core.pid.get_cloned();
    let read = pid.map(liveness_of);
    let resumed = match (pid, read, ends) {
        (Some(pid), Some(Liveness::Stopped), false) => i32::try_from(pid).is_ok_and(|pid| kill(Pid::from_raw(pid), Signal::SIGCONT).is_ok()),
        (Some(_) | None, _, _) => false,
    };
    let liveness = if resumed { pid.map(liveness_of) } else { read };
    let released = Released { pid, liveness, resumed, terminated: ends };
    core.released.set(Some(released.clone()));
    core.phase.send_if_modified(|phase| match phase {
        Phase::Exited { .. } | Phase::Failed { .. } => false,
        Phase::Starting | Phase::Running | Phase::Stopped(_) => {
            *phase = Phase::Exited { code: None };
            true
        }
    });
    released
}

fn collect(core: &Core, category: &str, chunk: &str) {
    let finished = core.output.with_mut(|output| {
        let mut held = output.partial.remove(category).unwrap_or_default();
        held.push_str(chunk);
        let mut pieces = held.split('\n').map(str::to_owned).collect_vec();
        let rest = pieces.pop().unwrap_or_default();
        if !rest.is_empty() {
            output.partial.insert(category.to_owned(), rest);
        }
        pieces
    });
    for line in finished {
        record(core, category, &line);
    }
}

fn record(core: &Core, category: &str, line: &str) {
    core.output.with_mut(|output| {
        let index = output.next;
        output.next = output.next.saturating_add(1);
        output.lines.push_back((index, if matches!(category, "stdout" | "console") { line.to_owned() } else { format!("[{category}] {line}") }));
        while output.lines.len() > KEPT_LINES {
            output.lines.pop_front();
        }
    });
}

fn flag(link: &Link, name: &str) -> bool { link.capabilities.with_mut(|capabilities| capabilities.get(name).and_then(Value::as_bool).unwrap_or_default()) }

fn text(value: &Value, key: &str) -> Option<String> { value.get(key).and_then(Value::as_str).map(str::to_owned) }

#[must_use]
pub(crate) fn source_is_newer(program: &Utf8Path, files: &[Utf8PathBuf]) -> Option<Utf8PathBuf> {
    let built = fs_err::metadata(program).and_then(|metadata| metadata.modified()).ok()?;
    files.iter().find(|file| fs_err::metadata(file).and_then(|metadata| metadata.modified()).is_ok_and(|changed| changed > built)).cloned()
}

async fn hosts_managed_runtime(pid: u32) -> bool {
    let listed = Command::new("lsof").args(["-p", &pid.to_string(), "-Fn"]).stdin(Stdio::null()).output().await;
    listed.is_ok_and(|output| String::from_utf8_lossy(&output.stdout).lines().any(|line| MANAGED.iter().any(|library| line.contains(library))))
}
