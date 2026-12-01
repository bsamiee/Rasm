use core::iter;
use core::net::SocketAddr;
use core::time::Duration;
use std::collections::BTreeMap;
use std::error::Report as Chain;

use camino::Utf8PathBuf;
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use rasm_mcp::{Call, McpError, Progress, Report, Routers, Row, Server, ToolError};
use rmcp::handler::server::common::Extension;
use rmcp::handler::server::wrapper::Parameters;
use rmcp::model::{JsonObject, MetaObject, ProgressNotificationParam, Tool};
use rmcp::service::RequestContext;
use rmcp::{RoleServer, tool, tool_router};
use schemars::JsonSchema;
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use serde_with::skip_serializing_none;
use tokio::sync::watch;
use tokio_util::sync::CancellationToken;
use tokio_util::task::TaskTracker;

use crate::adapter::{Adapter, Language, Request};
use crate::session::{Place, Registry, Session};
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

const SETTLE: Duration = Duration::from_secs(3);
const SESSION: &str = concat!(
    "Launch, attach, list, restart, or detach debug sessions. Launch and attach answer the session number, make that session the target of every later call, ",
    "then answer its first stop, its exit, or that it runs; breakpoints given here bind before the program runs",
);
const BREAKPOINTS: &str = concat!(
    "Add, remove, or replace line breakpoints (by line, or by the text of the line), function breakpoints, and exception filters, and answer each with its state (bound, pending, failed) ",
    "and its stops; conditions, hit counts, and logpoints the adapter does not declare are refused",
);
const RESUME: &str =
    "Continue, step, run until a line, or pause, then answer the next stop or the exit; wait answers the stop held or waits for one, and a wait that ends first answers the program running";
const READ: &str = "Read the stopped program: frames, scopes and their values, children of a value, threads, modules with their symbol status, the exception, or output";
const EVALUATE: &str = "Evaluate an expression in a frame, run a debugger console command, or set a variable or expression to value, and answer the result and what the program printed";

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
#[serde(untagged)]
pub(crate) enum At {
    Statement {
        #[schemars(description = "Text of the line to stop on, or a distinctive part of it, matched against the file as it is now")]
        statement: String,
        #[schemars(description = "Occurrence of statement nearest this line wins when the text occurs more than once")]
        near: Option<u32>,
    },
    Line {
        line: u32,
    },
}

#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
pub(crate) struct Spec {
    #[schemars(description = "Absolute source path, or for Python a source name in angle brackets (<string>, a text block name), which takes line alone")]
    pub(crate) file: String,
    #[serde(flatten)]
    pub(crate) at: At,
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
pub(crate) struct Start {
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

#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
pub(crate) struct Launch {
    pub(crate) language: Language,
    #[serde(flatten)]
    pub(crate) target: Launched,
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
    #[serde(flatten)]
    pub(crate) start: Start,
}

#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
pub(crate) struct Attach {
    pub(crate) language: Language,
    #[serde(flatten)]
    pub(crate) target: Attached,
    #[serde(flatten)]
    pub(crate) start: Start,
}

#[skip_serializing_none]
#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
#[serde(tag = "action", rename_all = "lowercase")]
#[schemars(extend("type" = "object"))]
pub(crate) enum Lifecycle {
    #[schemars(description = "Sessions and the target")]
    List,
    #[schemars(description = "Start program, module, test, or url under its language's debugger")]
    Launch(Launch),
    #[schemars(description = "Attach to pid, to a debug adapter listening at address, to a CDP websocket, or to an Adobe host by specifier")]
    Attach(Attach),
    #[schemars(description = "Launch or attach the session again as first started, its breakpoints kept, after a rebuild")]
    Restart { session: Option<u32> = None },
    #[schemars(description = "Clear every breakpoint, then end a launched program or let an attached one run")]
    Detach {
        session: Option<u32>,
        #[serde(default)]
        #[schemars(description = "End an attached program in place of leaving it running")]
        terminate: bool,
    },
}

#[derive(Debug, Clone, Deserialize, JsonSchema)]
pub(crate) struct Edit {
    pub(crate) session: Option<u32>,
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
    #[schemars(description = "Answer the stop held, or wait for the next stop or the exit")]
    Wait,
    Continue,
    Next,
    StepIn,
    StepOut,
    Pause,
    #[schemars(description = "Continue to this line")]
    Until(Location),
}

#[skip_serializing_none]
#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
pub(crate) struct Resume {
    pub(crate) action: Action,
    pub(crate) session: Option<u32> = None,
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
    #[schemars(description = "Children of the value reference names")]
    Value {
        #[schemars(description = "Ref from a stop or an earlier read")]
        reference: u64,
        start: Option<u64>,
        count: Option<u64>,
    },
    Threads,
    #[schemars(description = "Loaded modules with their symbol status")]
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
    pub(crate) session: Option<u32> = None,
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
    pub(crate) session: Option<u32>,
    #[schemars(description = "Expression, console command, or with value the variable name or expression to set")]
    pub(crate) expression: String,
    #[schemars(description = "Frame index, 0 the top")]
    pub(crate) frame: Option<usize>,
    pub(crate) target: Option<usize>,
    #[serde(flatten)]
    pub(crate) form: Form,
}

#[derive(Debug, Clone, derive_more::Display)]
enum Started {
    #[display("{}", _0.target)]
    Launch(Launch),
    #[display("{}", _0.target)]
    Attach(Attach),
}

#[derive(Debug, Clone)]
struct Held {
    session: Session,
    started: Started,
}

#[derive(Debug, Default)]
pub(crate) struct Debugging {
    sessions: BTreeMap<u32, Held>,
    target: Option<u32>,
    opened: u32,
}

impl Started {
    const fn parts(&self) -> (Language, &Start) {
        match self {
            Self::Launch(launch) => (launch.language, &launch.start),
            Self::Attach(attach) => (attach.language, &attach.start),
        }
    }
}

impl Debugging {
    fn held(&self, asked: Option<u32>) -> Result<(u32, Held), DerangError> {
        let found = asked.or(self.target).and_then(|key| self.sessions.get(&key).map(|held| (key, held.clone())));
        found.ok_or_else(|| DerangError::Session { asked, held: self.sessions.keys().copied().collect() })
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub(crate) struct Derang {
    tracker: TaskTracker,
    folder: Utf8PathBuf,
}

impl Server for Derang {
    type State = Debugging;

    fn notices(&self, state: &watch::Sender<Debugging>) -> impl Future<Output = Vec<Row>> + Send {
        core::future::ready(state.borrow().sessions.iter().flat_map(|(key, held)| held.session.noticed(*key)).collect())
    }
}

#[tool_router(vis = "pub(crate)")]
impl Derang {
    pub(crate) fn build(routers: &Routers<Self>, tracker: TaskTracker, folder: Utf8PathBuf) -> Result<Self, McpError> {
        routers.tools(Self::tool_router())?;
        Ok(Self { tracker, folder })
    }

    #[tool(description = SESSION, annotations(open_world_hint = false), meta = always_loaded())]
    async fn session(
        &self,
        Parameters(lifecycle): Parameters<Lifecycle>,
        Extension(state): Extension<watch::Sender<Debugging>>,
        Extension(progress): Extension<Progress>,
        context: RequestContext<RoleServer>,
    ) -> Answer {
        match lifecycle {
            Lifecycle::List => {
                let debugging = state.borrow();
                let rows = debugging.sessions.iter().map(|(key, held)| {
                    let facts = [Some(held.started.to_string()), held.session.state().phase.row(*key).value, (debugging.target == Some(*key)).then(|| "target".to_owned())];
                    Row::new(["session".to_owned(), key.to_string()]).value(held.started.parts().0).facts(facts.into_iter().flatten())
                });
                Ok(rows.chain(debugging.sessions.is_empty().then(|| Row::new(["sessions"]).value("none"))).collect())
            }
            Lifecycle::Launch(launch) => self.started(&state, Started::Launch(launch), None, &progress, &context).await,
            Lifecycle::Attach(attach) => self.started(&state, Started::Attach(attach), None, &progress, &context).await,
            Lifecycle::Restart { session } => {
                let (key, held) = state.borrow().held(session)?;
                let kept = held.session.state().registry.reset();
                held.session.release(true).await;
                self.started(&state, held.started, Some((key, kept)), &progress, &context).await
            }
            Lifecycle::Detach { session, terminate } => {
                let (key, held) = state.borrow().held(session)?;
                state.send_modify(|debugging| {
                    debugging.sessions.remove(&key);
                    debugging.target = debugging.target.filter(|target| *target != key).or_else(|| debugging.sessions.keys().last().copied());
                });
                let left = held.session.release(terminate).await;
                Ok([Row::new(["session".to_owned(), key.to_string()]).value("detached"), Row::new(["program"]).value(left)].into_iter().collect())
            }
        }
    }

    #[tool(description = BREAKPOINTS, annotations(destructive_hint = false, idempotent_hint = true, open_world_hint = false), meta = always_loaded())]
    async fn breakpoints(Parameters(edit): Parameters<Edit>, Extension(state): Extension<watch::Sender<Debugging>>) -> Answer {
        let (_, held) = state.borrow().held(edit.session)?;
        Ok(held.session.breakpoints(edit).await?.into_iter().collect())
    }

    #[tool(description = RESUME, annotations(destructive_hint = false, open_world_hint = false), meta = always_loaded())]
    async fn resume(
        Parameters(Resume { action, session, thread, target, wait_seconds }): Parameters<Resume>,
        Extension(state): Extension<watch::Sender<Debugging>>,
        Extension(progress): Extension<Progress>,
        context: RequestContext<RoleServer>,
    ) -> Answer {
        let (key, held) = state.borrow().held(session)?;
        let limit = match action {
            Action::Pause => SETTLE,
            Action::Wait => Duration::from_secs(wait_seconds.unwrap_or(60)),
            Action::Continue | Action::Next | Action::StepIn | Action::StepOut | Action::Until(_) => Duration::from_secs(wait_seconds.unwrap_or(30)),
        };
        let Some((after, temporary)) = held.session.resume(&action, thread, target).await? else { return Ok(held.session.snapshot(key).await.into_iter().collect()) };
        let phase = held.session.settle((action != Action::Wait).then_some(after), limit, reporter(&progress, &context, limit), &context.ct).await;
        if let Some(temporary) = temporary {
            held.session.forget(temporary).await?;
        }
        match (action == Action::Pause, held.session.stops() > after, phase.ended()) {
            (true, false, false) => Err(DerangError::Unpaused { waited: SETTLE }.into()),
            (true, true, false) if !held.session.in_program().await? => Err(DerangError::from(Fault::AdapterFrame).into()),
            (true | false, _, _) => Ok(held.session.snapshot(key).await.into_iter().collect()),
        }
    }

    #[tool(description = READ, annotations(read_only_hint = true, idempotent_hint = true, open_world_hint = false), meta = always_loaded())]
    async fn read(Parameters(read): Parameters<Read>, Extension(state): Extension<watch::Sender<Debugging>>) -> Answer {
        let (key, held) = state.borrow().held(read.session)?;
        Ok(held.session.read(key, read).await?.into_iter().collect())
    }

    #[tool(description = EVALUATE, annotations(open_world_hint = false), meta = always_loaded())]
    async fn evaluate(Parameters(evaluate): Parameters<Evaluate>, Extension(state): Extension<watch::Sender<Debugging>>, cancelled: CancellationToken) -> Answer {
        let (_, held) = state.borrow().held(evaluate.session)?;
        Ok(cancelled.run_until_cancelled(held.session.evaluate(evaluate)).await.ok_or_else(|| DerangError::from(Retry::Cancelled))??.into_iter().collect())
    }

    async fn started(&self, state: &watch::Sender<Debugging>, started: Started, again: Option<(u32, Registry)>, progress: &Progress, context: &RequestContext<RoleServer>) -> Answer {
        let root = rasm_mcp::roots(context).await.into_iter().next().map(Utf8PathBuf::try_from).transpose().map_err(DerangError::from)?;
        let caller = root.unwrap_or_else(|| self.folder.clone());
        let (again, kept) = again.unzip();
        let (language, start) = started.parts();
        let registry = kept.map_or_else(|| Registry::of(language, start.breakpoints.clone(), start.functions.clone(), start.exceptions.clone()), Ok)?;
        let ((adapter, configuration), request, waited) = match &started {
            Started::Launch(launch) => {
                let files = registry.places().into_iter().filter_map(|place| match place {
                    Place::File(file) => Some(file),
                    Place::Named(_) => None,
                });
                (Adapter::launched(launch, &caller, &files.collect::<Vec<_>>()).await?, Request::Launch { test: matches!(launch.target, Launched::Test(_)) }, 10)
            }
            Started::Attach(attach) => {
                let pid = match attach.target {
                    Attached::Pid(pid) => Some(pid),
                    Attached::Address(_) | Attached::Websocket(_) | Attached::Specifier(_) => None,
                };
                (Adapter::attached(attach, &caller).await?, Request::Attach { pid }, 0)
            }
        };
        let waited = Duration::from_secs(start.wait_seconds.unwrap_or(waited));
        let session = Session::open(adapter, request, configuration, registry, &self.tracker).await?;
        let mut key = 0;
        state.send_modify(|debugging| {
            key = again.unwrap_or_else(|| debugging.opened.saturating_add(1));
            debugging.opened = debugging.opened.max(key);
            debugging.sessions.insert(key, Held { session: session.clone(), started: started.clone() });
            debugging.target = Some(key);
        });
        session.settle(None, waited, reporter(progress, context, waited), &context.ct).await;
        let tracer = session.state().tracer.map(|tracer| Row::new(["tracer"]).value(tracer));
        Ok(iter::once(Row::new(["session"]).value(key)).chain(tracer).chain(session.snapshot(key).await).collect())
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn followed(tool: fn() -> Tool, given: &impl Serialize) -> Option<Call> {
    Call::new(tool().name, given).inspect_err(|error| tracing::debug!({ EXCEPTION_MESSAGE } = %Chain::new(error), "follow-up call unencoded")).ok()
}

fn always_loaded() -> MetaObject { MetaObject(JsonObject::from_iter([("anthropic/alwaysLoad".to_owned(), Value::Bool(true))])) }

fn reporter<'call>(progress: &'call Progress, context: &'call RequestContext<RoleServer>, limit: Duration) -> impl Fn(Duration, Option<String>) + 'call {
    move |elapsed, message| {
        if let Some(token) = context.meta.get_progress_token() {
            progress.report(message.into_iter().fold(ProgressNotificationParam::new(token, elapsed.as_secs_f64()).with_total(limit.as_secs_f64()), ProgressNotificationParam::with_message));
        }
    }
}
