use core::net::SocketAddr;
use core::time::Duration;
use core::{iter, mem};
use std::collections::{BTreeMap, VecDeque};
use std::sync::Arc;
use std::sync::nonpoison::Mutex;

use camino::Utf8PathBuf;
use futures::FutureExt as _;
use jiff::{SignedDuration, Timestamp};
use rasm_mcp::{McpError, Progress, Report, Routers, Row, Server, ToolError};
use rmcp::handler::server::common::Extension;
use rmcp::handler::server::wrapper::Parameters;
use rmcp::service::RequestContext;
use rmcp::{RoleServer, tool, tool_router};
use schemars::JsonSchema;
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use serde_with::skip_serializing_none;
use tokio::time;
use tokio_util::sync::CancellationToken;
use tokio_util::task::{AbortOnDropHandle, TaskTracker};
use uuid::Uuid;

use crate::adapter::Language;
use crate::session::{Pydevd, Registry, Session};
use crate::{DerangError, Fault, Retry};

// --- [TYPES] ---------------------------------------------------------------------------

type Answer = Result<Report, ToolError<DerangError>>;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Deserialize, JsonSchema)]
#[serde(rename_all = "lowercase")]
pub(crate) enum Context {
    #[default]
    #[schemars(description = "Evaluate an expression of the program")]
    Watch,
    #[schemars(description = "Run a debugger console command: an lldb command for C, C++, Rust, and Swift (process handle, memory read, image lookup), a console line for the other adapters")]
    Repl,
}

// --- [CONSTANTS] -----------------------------------------------------------------------

pub(crate) const RETENTION: SignedDuration = SignedDuration::from_hours(4);
const SETTLE: Duration = Duration::from_secs(3);

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize, JsonSchema, derive_more::Display)]
#[serde(transparent)]
#[schemars(transparent, description = "Session id that session launch or attach answered")]
pub(crate) struct SessionId(Uuid);

#[derive(Debug, Clone, Copy, derive_more::Display)]
pub(crate) enum Ending {
    #[display("detached")]
    Detached,
    #[display("idle for {RETENTION:#}")]
    Idle,
}

#[derive(Debug, Clone, Copy)]
struct Ended {
    by: Ending,
    at: Timestamp,
}

#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
#[serde(untagged)]
pub(crate) enum Spec {
    Statement {
        #[serde(flatten)]
        options: BreakpointOptions,
        #[schemars(description = "Text of the line to stop on, or a distinctive part of it, matched against the file as it is now")]
        statement: String,
        #[schemars(description = "Occurrence of statement nearest this line wins when the text occurs more than once")]
        near: Option<u32>,
    },
    Line {
        #[serde(flatten)]
        options: BreakpointOptions,
        line: u32,
    },
}

#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
pub(crate) struct BreakpointOptions {
    #[schemars(description = "Absolute source path, or for Python a source name in angle brackets (<string>, a text block name), which takes line alone")]
    pub(crate) file: String,
    #[schemars(description = "Stop only when this expression is true")]
    pub(crate) condition: Option<String>,
    #[schemars(description = "Stop on this hit count, in the adapter's syntax (\"3\", \">=5\")")]
    pub(crate) hit: Option<String>,
    #[schemars(description = "Logpoint: print this message, {expression} interpolated, in place of stopping")]
    pub(crate) log: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
pub(crate) struct FunctionSpec {
    pub(crate) name: String,
    pub(crate) condition: Option<String>,
    pub(crate) hit: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub(crate) struct Location {
    #[schemars(description = "Absolute source path, or for Python a source name in angle brackets")]
    pub(crate) file: String,
    pub(crate) line: u32,
}

#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
pub(crate) struct Start<T> {
    pub(crate) language: Language,
    #[serde(flatten)]
    pub(crate) target: T,
    #[schemars(
        with = "Option<String>",
        description = "Working folder whose project gives the environment; launch defaults to the program's folder and runs a test where its Nx test target runs, attach to the target's folder"
    )]
    pub(crate) cwd: Option<Utf8PathBuf>,
    #[serde(default)]
    #[schemars(description = "Stop at the first line or instruction, or as soon as the attach completes")]
    pub(crate) stop_on_entry: bool,
    #[serde(default)]
    #[schemars(description = "Adapter launch or attach keys laid over the generated configuration (initCommands, postRunCommands), a null removing a generated key")]
    pub(crate) settings: Map<String, Value>,
    #[serde(default)]
    pub(crate) breakpoints: Vec<Spec>,
    #[serde(default)]
    pub(crate) functions: Vec<FunctionSpec>,
    #[schemars(description = "Exception filters of the adapter; its defaults when absent")]
    pub(crate) exceptions: Option<Vec<String>>,
    #[schemars(range(max = 300), description = "Seconds to wait for a stop or the exit; default 10 for launch, 0 for attach")]
    pub(crate) wait_seconds: Option<u64>,
}

#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema, strum::IntoStaticStr, derive_more::Display)]
#[serde(rename_all = "lowercase")]
#[strum(serialize_all = "lowercase")]
pub(crate) enum Launched {
    #[schemars(description = "Program to run: a script, a built binary, a DLL, or a bundle; absolute")]
    Program(#[schemars(with = "String")] Utf8PathBuf),
    #[schemars(description = "Python: run this module in place of a program")]
    Module(String),
    #[schemars(description = "Python: one pytest node id; runs in the environment of its Nx test target and stops where the test fails")]
    Test(String),
    #[schemars(description = "JavaScript: open this URL in a browser js-debug starts")]
    Url(String),
}

#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
pub(crate) struct Launch {
    #[serde(flatten)]
    pub(crate) program: Launched,
    #[serde(default)]
    pub(crate) args: Vec<String>,
    #[serde(default)]
    #[schemars(description = "Variables laid over the project's environment")]
    pub(crate) env: BTreeMap<String, String>,
    #[schemars(with = "Option<String>", description = "Python: interpreter to run; uv's choice for the program's folder, or for a script its metadata, when absent")]
    pub(crate) python: Option<Utf8PathBuf>,
    #[serde(default)]
    #[schemars(description = "Follow child processes the program starts")]
    pub(crate) children: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema, strum::IntoStaticStr, derive_more::Display)]
#[serde(rename_all = "lowercase")]
#[strum(serialize_all = "lowercase")]
pub(crate) enum Attached<P = u32> {
    #[display("pid {_0}")]
    Pid(P),
    #[schemars(description = "host:port of a debug adapter listening there (debugpy.listen, lldb-dap or CodeLLDB in server mode), or for JavaScript a Node inspector")]
    Address(SocketAddr),
    #[schemars(description = "JavaScript: a CDP websocket URL (a page, a worker, workerd)")]
    Websocket(String),
    #[schemars(description = "ExtendScript: the Adobe host's settings specifier")]
    Specifier(String),
}

#[derive(Debug, Clone, derive_more::Display)]
pub(crate) enum Opened {
    #[display("{}", _0.program)]
    Launch(Launch),
    Attach(Attached),
}

#[skip_serializing_none]
#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
#[serde(tag = "action", rename_all = "lowercase")]
#[schemars(extend("type" = "object"))]
pub(crate) enum Lifecycle {
    List,
    Launch(Start<Launch>),
    Attach(Start<Attached>),
    #[schemars(description = "Launch or attach the session again as first started, its id and breakpoints kept, after a rebuild")]
    Restart {
        session: SessionId,
    },
    #[schemars(description = "Clear every breakpoint, then end a launched program or let an attached one run")]
    Detach {
        session: SessionId,
        #[serde(default)]
        #[schemars(description = "End an attached program in place of leaving it running")]
        terminate: bool,
    },
}

#[derive(Debug, Clone, Deserialize, JsonSchema)]
pub(crate) struct Edit {
    pub(crate) session: SessionId,
    #[serde(default)]
    pub(crate) add: Vec<Spec>,
    #[serde(default)]
    pub(crate) remove: Vec<Location>,
    #[schemars(description = "Replaces every function breakpoint")]
    pub(crate) functions: Option<Vec<FunctionSpec>>,
    #[schemars(description = "Replaces the exception filters")]
    pub(crate) exceptions: Option<Vec<String>>,
    #[serde(default)]
    #[schemars(description = "Removes every line breakpoint before the rest of the call")]
    pub(crate) clear: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "snake_case")]
pub(crate) enum Action {
    Wait,
    Continue,
    Next,
    StepIn,
    StepOut,
    Pause,
    Until(Location),
}

#[skip_serializing_none]
#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
pub(crate) struct Resume {
    pub(crate) action: Action,
    pub(crate) session: SessionId,
    pub(crate) thread: Option<i64> = None,
    pub(crate) target: Option<usize> = None,
    #[schemars(range(max = 300), description = "Seconds to wait for the next stop or the exit; default 30 after an action, 60 for wait")]
    pub(crate) wait_seconds: Option<u64> = None,
}

#[skip_serializing_none]
#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
#[serde(tag = "of", rename_all = "lowercase")]
pub(crate) enum Of {
    Frames {
        thread: Option<i64> = None,
        start: Option<u64> = None,
    },
    #[schemars(description = "Every scope of frame with its values, or the one scope names")]
    Scopes {
        thread: Option<i64> = None,
        #[serde(default)]
        #[schemars(description = "Frame index, 0 the top")]
        frame: usize = 0,
        scope: Option<String> = None,
    },
    Value {
        #[schemars(description = "Ref from a stop or an earlier read")]
        reference: u64,
        start: Option<u64>,
        count: Option<u64>,
    },
    Threads,
    Modules { start: Option<u64>, count: Option<u64> },
    Exception { thread: Option<i64> },
    #[schemars(description = "Program output and adapter lines from line since on")]
    Output {
        #[serde(default)]
        #[schemars(description = "Line to read from, the next value of the last read")]
        since: u64,
    },
}

#[skip_serializing_none]
#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
pub(crate) struct Read {
    pub(crate) session: SessionId,
    #[serde(flatten)]
    pub(crate) of: Of,
    pub(crate) target: Option<usize> = None,
}

#[derive(Debug, Clone, Deserialize, JsonSchema)]
#[serde(untagged)]
pub(crate) enum Form {
    Set {
        #[schemars(description = "Set expression to this value")]
        value: String,
        #[schemars(description = "Ref of the scope or value holding the variable expression names")]
        reference: Option<u64>,
    },
    Evaluated {
        #[serde(default)]
        context: Context,
    },
}

#[derive(Debug, Clone, Deserialize, JsonSchema)]
pub(crate) struct Evaluate {
    pub(crate) session: SessionId,
    #[schemars(description = "Expression, console command, or with value the variable name or expression to set")]
    pub(crate) expression: String,
    #[schemars(description = "Frame index, 0 the top")]
    pub(crate) frame: Option<usize>,
    pub(crate) target: Option<usize>,
    #[serde(flatten)]
    pub(crate) form: Form,
}

#[derive(Debug, Default)]
struct Store {
    live: BTreeMap<SessionId, (Session, AbortOnDropHandle<()>)>,
    ended: VecDeque<(SessionId, Ended)>,
}

// --- [SERVICES] ------------------------------------------------------------------------

#[derive(Debug)]
struct Sessions {
    store: Mutex<Store>,
    started: Timestamp,
    tracker: TaskTracker,
}

impl Sessions {
    fn hold(self: &Arc<Self>, id: SessionId, session: Session) {
        let idle = self.idle(id);
        drop(self.store.with_mut(|store| store.live.insert(id, (session, idle))));
    }

    fn held(self: &Arc<Self>, id: SessionId) -> Result<Session, DerangError> {
        self.store.with_mut(|store| match store.live.get_mut(&id) {
            Some((session, idle)) => {
                *idle = self.idle(id);
                Ok(session.clone())
            }
            None => Err(store.ended.iter().find(|(ended, _)| *ended == id).map_or(DerangError::Unknown { session: id, started: self.started }, |&(_, Ended { by, at })| DerangError::Ended {
                session: id,
                by,
                at,
            })),
        })
    }

    fn end(&self, id: SessionId, by: Ending) -> Option<Session> {
        const ENDED: usize = 64;
        self.store.with_mut(|store| {
            let (session, _) = store.live.remove(&id)?;
            store.ended.push_front((id, Ended { by, at: Timestamp::now() }));
            store.ended.truncate(ENDED);
            Some(session)
        })
    }

    fn listed(&self) -> Vec<(SessionId, Session)> { self.store.with_mut(|store| store.live.iter().map(|(id, (session, _))| (*id, session.clone())).collect()) }

    fn idle(self: &Arc<Self>, id: SessionId) -> AbortOnDropHandle<()> {
        let sessions = Arc::downgrade(self);
        AbortOnDropHandle::new(self.tracker.spawn(time::sleep(RETENTION.unsigned_abs()).map(move |()| drop(sessions.upgrade().and_then(|held| held.end(id, Ending::Idle))))))
    }
}

#[derive(Debug, Clone)]
pub(crate) struct Derang {
    folder: Utf8PathBuf,
    sessions: Arc<Sessions>,
}

impl Server for Derang {
    async fn drain(&self) { drop(self.sessions.store.with_mut(mem::take)); }
}

#[tool_router(vis = "pub(crate)")]
impl Derang {
    pub(crate) fn build(routers: &Routers<Self>, folder: Utf8PathBuf) -> Result<Self, McpError> {
        routers.tools(Self::tool_router())?;
        Ok(Self { folder, sessions: Arc::new(Sessions { store: Mutex::default(), started: Timestamp::now(), tracker: routers.tracker() }) })
    }

    #[tool(
        description = format!(
            concat!(
                "Launch, attach, list, restart, or detach debug sessions. Launch and attach answer a session id every later call names, ",
                "then answer its first stop, its exit, or that it runs; breakpoints given here bind before the program runs. ",
                "A session idle for {:#} ends, and a restart of this server ends every session",
            ),
            RETENTION,
        ),
        annotations(open_world_hint = false)
    )]
    async fn session(&self, Parameters(lifecycle): Parameters<Lifecycle>, Extension(progress): Extension<Progress>, context: RequestContext<RoleServer>) -> Answer {
        match lifecycle {
            Lifecycle::List => {
                let listed = self.sessions.listed();
                let rows = listed.iter().map(|(id, session)| {
                    let facts = [Some(session.started.target.to_string()), session.debuggee().phase.row(*id).value];
                    Row::new(["session".to_owned(), id.to_string()]).value(session.started.language).facts(facts.into_iter().flatten())
                });
                Ok(rows.chain(listed.is_empty().then(|| Row::new(["sessions"]).value("none"))).collect())
            }
            Lifecycle::Launch(start) => self.started(SessionId(Uuid::new_v4()), Start { target: Opened::Launch(start.target), ..start }, None, &progress, &context).await,
            Lifecycle::Attach(start) => self.started(SessionId(Uuid::new_v4()), Start { target: Opened::Attach(start.target), ..start }, None, &progress, &context).await,
            Lifecycle::Restart { session: id } => {
                let session = self.sessions.held(id)?;
                let kept = session.debuggee().registry.reset();
                session.release(false).await;
                self.started(id, session.started.clone(), Some(kept), &progress, &context).await
            }
            Lifecycle::Detach { session: id, terminate } => {
                let session = self.sessions.held(id)?;
                drop(self.sessions.end(id, Ending::Detached));
                let left = session.release(terminate).await;
                Ok([Row::new(["session".to_owned(), id.to_string()]).value("detached"), Row::new(["program"]).value(left)].into_iter().collect())
            }
        }
    }

    #[tool(
        description = concat!(
            "List or edit line and function breakpoints and exception filters. A call with no edits lists breakpoint states and stop counts. ",
            "Line breakpoints take a file and line number or statement. Conditions, hit counts, and logpoints require adapter support",
        ),
        annotations(destructive_hint = false, idempotent_hint = true, open_world_hint = false)
    )]
    async fn breakpoints(&self, Parameters(edit): Parameters<Edit>) -> Answer { self.within(edit.session, async |session| session.breakpoints(edit).await).await }

    #[tool(
        description = concat!(
            "Continue, step, run until a line, or pause, then answer the next stop or the exit; ",
            "wait answers the stop held or waits for one, and a wait that ends first answers the program running",
        ),
        annotations(destructive_hint = false, open_world_hint = false)
    )]
    async fn resume(
        &self,
        Parameters(Resume { action, session: id, thread, target, wait_seconds }): Parameters<Resume>,
        Extension(progress): Extension<Progress>,
        context: RequestContext<RoleServer>,
    ) -> Answer {
        let limit = match action {
            Action::Pause => SETTLE,
            Action::Wait => Duration::from_secs(wait_seconds.unwrap_or(60)),
            Action::Continue | Action::Next | Action::StepIn | Action::StepOut | Action::Until(_) => Duration::from_secs(wait_seconds.unwrap_or(30)),
        };
        self.within(id, async |session| {
            let Some((after, temporary)) = session.resume(&action, thread, target).await? else { return Ok(session.snapshot().await) };
            let phase = session.settle((action != Action::Wait).then_some(after), limit, reporter(&progress, limit), &context.ct).await;
            if let Some(temporary) = temporary {
                session.forget(temporary).await?;
            }
            match (action == Action::Pause, session.stops() > after, phase.ended()) {
                (true, false, false) => Err(DerangError::Unpaused { waited: SETTLE }),
                (true, true, false) if !session.in_program().await? => Err(Fault::AdapterFrame.into()),
                (true | false, _, _) => Ok(session.snapshot().await),
            }
        })
        .await
    }

    #[tool(
        description = "Read the stopped program: frames, scopes and their values, children of a value, threads, modules with their symbol status, the exception, or output",
        annotations(read_only_hint = true, idempotent_hint = true, open_world_hint = false)
    )]
    async fn read(&self, Parameters(read): Parameters<Read>) -> Answer { self.within(read.session, async |session| session.read(read).await).await }

    #[tool(
        description = "Evaluate an expression in a frame, run a debugger console command, or set a variable or expression to value, and answer the result and what the program printed",
        annotations(open_world_hint = false)
    )]
    async fn evaluate(&self, Parameters(evaluate): Parameters<Evaluate>, cancelled: CancellationToken) -> Answer {
        self.within(evaluate.session, async |session| cancelled.run_until_cancelled(session.evaluate(evaluate)).await.unwrap_or(Err(Retry::Cancelled.into()))).await
    }

    async fn started(&self, id: SessionId, started: Start<Opened>, kept: Option<Registry>, progress: &Progress, context: &RequestContext<RoleServer>) -> Answer {
        let registry = kept.map_or_else(|| Registry::of(&started), Ok)?;
        let seconds = match started.target {
            Opened::Launch(_) => 10,
            Opened::Attach(_) => 0,
        };
        let waited = Duration::from_secs(started.wait_seconds.unwrap_or(seconds));
        let session = Session::open(id, started, &self.folder, registry, &self.sessions.tracker).await?;
        self.sessions.hold(id, session.clone());
        session.settle(None, waited, reporter(progress, waited), &context.ct).await;
        let tracer = session.debuggee().tracer.map(|Pydevd { using_cython }| Row::new(["tracer"]).value(if using_cython { "compiled" } else { "pure python" }));
        Ok(iter::once(Row::new(["session"]).value(id)).chain(tracer).chain(session.snapshot().await).collect())
    }

    async fn within(&self, id: SessionId, call: impl AsyncFnOnce(Session) -> Result<Vec<Row>, DerangError>) -> Answer {
        let session = self.sessions.held(id)?;
        let events = session.notices();
        let rows = call(session).await.map_err(|source| DerangError::Session { session: id, source: Box::new(source) })?;
        Ok(events.into_iter().chain(rows).collect())
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn reporter(progress: &Progress, limit: Duration) -> impl Fn(Duration, Option<String>) + '_ { move |elapsed, message| progress.report(elapsed.as_secs_f64(), Some(limit.as_secs_f64()), message) }
