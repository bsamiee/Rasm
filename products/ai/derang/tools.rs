use core::iter;
use core::net::SocketAddr;
use core::num::NonZero;
use core::time::Duration;
use std::collections::BTreeMap;
use std::sync::Arc;

use camino::Utf8PathBuf;
use dap_types::DataBreakpointAccessType;
use jiff::SignedDuration;
use rasm_mcp::{Handle as _, Handles, McpError, Progress, Report, Routers, Row, Server, ToolError};
use rmcp::handler::server::common::Extension;
use rmcp::handler::server::wrapper::Parameters;
use rmcp::{tool, tool_router};
use schemars::JsonSchema;
use serde::de::DeserializeOwned;
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use serde_with::skip_serializing_none;
use tokio_util::sync::CancellationToken;
use tokio_util::task::TaskTracker;
use uuid::Uuid;

use crate::adapter::Language;
use crate::session::breakpoints::{self, Registry};
use crate::session::{Session, inspection, stops};
use crate::{Called, DerangError, Retry};

// --- [TYPES] ---------------------------------------------------------------------------

type Answer = Result<Report, ToolError<DerangError>>;

pub(crate) trait Opening: DeserializeOwned + JsonSchema + Into<Opened> {
    fn seconds() -> u64;

    fn implied(&self) -> Result<Language, Retry>;
}

#[derive(Debug, Clone, Default, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "lowercase")]
pub(crate) enum Context {
    #[default]
    #[schemars(description = "Evaluate an expression of the program")]
    Watch,
    #[schemars(description = "Run a debugger console command: an lldb command for C, C++, Rust, and Swift (process handle, memory read, image lookup), a console line for the other adapters")]
    Repl,
    #[schemars(description = "Evaluate an expression to its whole value, which watch answers as the adapter's shortened preview")]
    Clipboard,
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "lowercase")]
pub(crate) enum Every {
    All,
}

// --- [CONSTANTS] -----------------------------------------------------------------------

pub(crate) const RETENTION: SignedDuration = SignedDuration::from_hours(4);

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize, JsonSchema, derive_more::Display, derive_more::From)]
#[serde(transparent)]
#[schemars(transparent, description = "Session id that session launch or attach answered")]
pub(crate) struct SessionId(Uuid);

#[skip_serializing_none]
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub(crate) struct Spec {
    #[serde(flatten)]
    pub(crate) point: Point,
    #[schemars(description = "Stop only when this expression is true")]
    pub(crate) condition: Option<String>,
    #[schemars(description = "Stop on this hit count in the adapter's own syntax: an expression such as >=5 or %2 for debugpy and js-debug, a count for lldb-dap, CodeLLDB, and DNCDbg")]
    pub(crate) hit: Option<String>,
}

#[skip_serializing_none]
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(untagged)]
pub(crate) enum Point {
    Source {
        #[schemars(description = "Absolute source path, or a source a frame or sources row names by URL or angle-bracket name (<string>, <node_internals>/main.js), which takes line alone")]
        file: String,
        #[serde(flatten)]
        line: Line,
        #[schemars(description = "Logpoint: print this message, {expression} interpolated, in place of stopping")]
        log: Option<String>,
    },
    Function {
        #[schemars(description = "Function to stop on entering, named as the adapter resolves it")]
        function: String,
    },
    Data {
        #[schemars(description = "Data breakpoint: variable whose memory to watch, stopping on its access")]
        watch: String,
        #[schemars(description = "Ref of the structured value holding watch as a child")]
        reference: Option<u64>,
        #[schemars(description = "Frame index whose scope names watch, 0 the top")]
        frame: Option<usize>,
        #[schemars(description = "Access that stops the program; the adapter's default when absent")]
        access: Option<DataBreakpointAccessType>,
    },
}

#[skip_serializing_none]
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(untagged)]
pub(crate) enum Line {
    Number {
        line: u32,
    },
    Statement {
        #[schemars(description = "Text of the line to stop on, or a distinctive part of it, matched against the file as it is now")]
        statement: String,
        #[schemars(description = "Occurrence of statement nearest this line wins when the text occurs more than once")]
        near: Option<u32>,
    },
}

#[skip_serializing_none]
#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
pub(crate) struct Catch {
    #[schemars(description = "Exception filter the adapter declares, as breakpoints lists them")]
    pub(crate) filter: String,
    #[schemars(description = "Stop only when this expression is true for the exception, where the filter takes conditions")]
    pub(crate) condition: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub(crate) struct Location {
    #[schemars(description = "Absolute source path, or for Python a source name in angle brackets")]
    pub(crate) file: String,
    pub(crate) line: u32,
}

#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
#[serde(bound(deserialize = "T: Opening, L: DeserializeOwned + JsonSchema"))]
#[schemars(bound = "T: Opening, L: JsonSchema")]
pub(crate) struct Start<T, L = Language> {
    #[schemars(description = "Language of the program, required with program, pid, address, wait, and core; module and test imply python, url and websocket javascript, specifier extendscript")]
    pub(crate) language: L,
    #[serde(flatten)]
    pub(crate) target: T,
    #[schemars(with = "Option<String>", description = "Working folder whose project gives the environment; launch defaults to the folder of the program or test, attach to the target's")]
    pub(crate) cwd: Option<Utf8PathBuf>,
    #[serde(default)]
    #[schemars(description = "Stop at the first line or instruction, or as soon as the attach completes")]
    pub(crate) stop_on_entry: bool,
    #[serde(default)]
    #[schemars(description = "Follow child processes the program starts")]
    pub(crate) children: bool,
    #[serde(default)]
    #[schemars(description = "Adapter launch or attach keys laid over the generated configuration (initCommands, postRunCommands), a null removing a generated key")]
    pub(crate) settings: Map<String, Value>,
    #[serde(default)]
    pub(crate) breakpoints: Vec<Spec>,
    #[schemars(description = "Exception filters to arm; the adapter's defaults when absent")]
    pub(crate) exceptions: Option<Vec<Catch>>,
    #[serde(default = "<T as Opening>::seconds")]
    #[schemars(range(max = 300), description = "Seconds to wait for a stop or the exit")]
    pub(crate) wait_seconds: u64,
}

impl<T> Start<T, Option<Language>>
where T: Opening
{
    fn opened(self) -> Result<Start<Opened>, DerangError> {
        let language = self.language.map_or_else(|| self.target.implied(), Ok)?;
        Ok(Start { language, target: self.target.into(), ..self })
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema, strum::IntoStaticStr, derive_more::Display)]
#[serde(rename_all = "lowercase")]
#[strum(serialize_all = "lowercase")]
pub(crate) enum Launched {
    #[schemars(description = "Program to run: a script, a built binary, a DLL, or a bundle; absolute")]
    Program(#[schemars(with = "String")] Utf8PathBuf),
    #[schemars(description = "Python: run this module in place of a program")]
    Module(String),
    #[schemars(description = "Python: pytest node id run by python, else uv's interpreter for cwd or the test's folder, stopping where it fails; a test outside its uv project takes it as cwd")]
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
}

impl Opening for Launch {
    fn seconds() -> u64 { 10 }

    fn implied(&self) -> Result<Language, Retry> {
        match &self.program {
            Launched::Module(_) | Launched::Test(_) => Ok(Language::Python),
            Launched::Url(_) => Ok(Language::Javascript),
            unnamed @ Launched::Program(_) => Err(Retry::Language { target: unnamed.into() }),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema, strum::IntoStaticStr, derive_more::Display)]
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
    #[display("next launch of {_0}")]
    #[schemars(description = "Native: program path, attaching to its next launch (waitFor), as a test runner's debugger start needs")]
    Wait(#[schemars(with = "String")] Utf8PathBuf),
    #[serde(untagged)]
    #[display("core {core}")]
    Core {
        #[schemars(with = "String", description = "Native: core file read with program through lldb-dap or CodeLLDB coreFile")]
        core: Utf8PathBuf,
        #[schemars(with = "String", description = "Executable that wrote core")]
        program: Utf8PathBuf,
    },
}

impl Opening for Attached {
    fn seconds() -> u64 { 0 }

    fn implied(&self) -> Result<Language, Retry> {
        match self {
            Self::Websocket(_) => Ok(Language::Javascript),
            Self::Specifier(_) => Ok(Language::Extendscript),
            unnamed @ (Self::Pid(_) | Self::Address(_) | Self::Wait(_) | Self::Core { core: _, program: _ }) => Err(Retry::Language { target: unnamed.into() }),
        }
    }
}

#[derive(Debug, Clone, derive_more::Display, derive_more::From)]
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
    Launch(Start<Launch, Option<Language>>),
    Attach(Start<Attached, Option<Language>>),
    #[schemars(description = "Launch or attach the session again as first started, its id and breakpoints kept, after a rebuild")]
    Restart {
        session: SessionId,
        #[schemars(range(max = 300), description = "Seconds to wait for a stop or the exit; the session's launch or attach wait when absent")]
        wait_seconds: Option<u64> = None,
    },
    #[schemars(description = "Clear every breakpoint, then end a launched program or let an attached one run")]
    Detach {
        session: SessionId,
        #[serde(default)]
        #[schemars(description = "End an attached program in place of leaving it running")]
        terminate: bool,
    },
}

#[skip_serializing_none]
#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
pub(crate) struct Edit {
    pub(crate) session: SessionId,
    #[serde(default)]
    #[schemars(description = "Breakpoints to set: source lines, functions, or data")]
    pub(crate) add: Vec<Spec>,
    #[serde(default)]
    #[schemars(description = "Breakpoints to remove, named as add names them")]
    pub(crate) remove: Vec<Point>,
    #[schemars(description = "Replaces the armed exception filters")]
    pub(crate) exceptions: Option<Vec<Catch>>,
    #[serde(default)]
    #[schemars(description = "Removes every breakpoint before the rest of the call")]
    pub(crate) clear: bool,
}

#[skip_serializing_none]
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(tag = "action", rename_all = "snake_case")]
pub(crate) enum Action {
    Wait,
    Continue,
    Next,
    StepIn {
        #[schemars(description = "Call on the line to step into, by the label the adapter's step-in targets give it; the first call when absent")]
        into: Option<String> = None,
    },
    StepOut,
    Pause,
    Until(Location),
    #[schemars(description = "Move the stopped thread to this line without running the code between")]
    Goto(Location),
    RestartFrame {
        #[serde(default)]
        #[schemars(description = "Frame index to run again from its start, 0 the top")]
        frame: usize = 0,
    },
}

#[skip_serializing_none]
#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
pub(crate) struct Resume {
    #[serde(flatten)]
    pub(crate) action: Action,
    pub(crate) session: SessionId,
    pub(crate) thread: Option<i64> = None,
    pub(crate) program: Option<usize> = None,
    #[serde(default = "Resume::wait")]
    #[schemars(range(max = 300), description = "Seconds to wait for the next stop or the exit")]
    pub(crate) wait_seconds: u64 = Self::wait(),
}

impl Resume {
    const fn wait() -> u64 { 30 }
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, JsonSchema)]
#[serde(untagged)]
pub(crate) enum Thread {
    Id(i64),
    #[schemars(description = "Every thread of the program")]
    Every(Every),
}

#[skip_serializing_none]
#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
#[serde(tag = "of", rename_all = "lowercase")]
pub(crate) enum Subject {
    Frames {
        thread: Option<Thread> = None,
        start: Option<u64> = None,
        count: Option<u64> = None,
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
        start: Option<u64> = None,
        count: Option<u64> = None,
        #[schemars(description = "Levels of children read below the value, 1 when absent")]
        depth: Option<NonZero<u8>> = None,
    },
    Threads,
    Modules {
        start: Option<u64> = None,
        count: Option<u64> = None,
        #[schemars(description = "Text a module name holds")]
        name: Option<String> = None,
    },
    #[schemars(description = "Sources the adapter loaded, with their source refs")]
    Sources,
    #[schemars(description = "Text of the source a frame or sources row names by its source ref")]
    Source {
        #[schemars(description = "Source ref a frame or sources row names")]
        reference: u64,
    },
    Exception {
        thread: Option<i64> = None,
    },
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
    pub(crate) of: Subject,
    pub(crate) program: Option<usize> = None,
}

#[skip_serializing_none]
#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
#[serde(untagged)]
pub(crate) enum Form {
    Set {
        #[schemars(description = "Set expression to this value")]
        value: String,
        #[schemars(description = "Ref of the structured value whose child expression names; the frame's scopes when absent")]
        reference: Option<u64>,
    },
    Evaluated {
        #[serde(default)]
        context: Context,
    },
}

#[skip_serializing_none]
#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
pub(crate) struct Evaluate {
    pub(crate) session: SessionId,
    #[schemars(description = "Expression, console command, or with value the variable name or expression to set")]
    pub(crate) expression: String,
    #[schemars(description = "Frame index, 0 the top")]
    pub(crate) frame: Option<usize> = None,
    pub(crate) thread: Option<i64> = None,
    pub(crate) program: Option<usize> = None,
    #[serde(flatten)]
    pub(crate) form: Form,
}

// --- [SERVICES] ------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub(crate) struct Derang {
    folder: Utf8PathBuf,
    sessions: Arc<Handles<SessionId, Session>>,
    tracker: TaskTracker,
}

impl Server for Derang {
    async fn drain(&self) { self.sessions.drain().for_each(drop); }
}

#[tool_router(vis = "pub(crate)")]
impl Derang {
    pub(crate) fn build(routers: &Routers<Self>, folder: Utf8PathBuf) -> Result<Self, McpError> {
        routers.tools(Self::tool_router())?;
        Ok(Self { folder, sessions: Handles::new(RETENTION, routers.tracker()), tracker: routers.tracker() })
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
    async fn session(&self, Parameters(lifecycle): Parameters<Lifecycle>, Extension(progress): Extension<Progress>, cancelled: CancellationToken) -> Answer {
        let called = Called::Session(lifecycle.clone());
        match lifecycle {
            Lifecycle::List => {
                let listed = self.sessions.list();
                let rows = listed.iter().map(|(id, session)| {
                    let facts = [session.start.target.to_string(), session.read(|held| held.phase.to_string())];
                    Row::new(["session".to_owned(), id.to_string()]).value(session.start.language).facts(facts)
                });
                Ok(rows.chain(listed.is_empty().then(|| Row::new(["sessions"]).value("none"))).collect())
            }
            Lifecycle::Launch(start) => self.start(SessionId::mint(), called, start.opened()?, None, &progress, &cancelled).await,
            Lifecycle::Attach(start) => self.start(SessionId::mint(), called, start.opened()?, None, &progress, &cancelled).await,
            Lifecycle::Restart { session: id, wait_seconds } => {
                let session = self.sessions.get(id).map_err(DerangError::from)?;
                let kept = session.read(|held| held.registry.clone());
                session.release(false).await;
                let start = Start { wait_seconds: wait_seconds.unwrap_or(session.start.wait_seconds), ..session.start.clone() };
                self.start(id, called, start, Some(kept), &progress, &cancelled).await
            }
            Lifecycle::Detach { session: id, terminate } => {
                let session = self.sessions.get(id).map_err(DerangError::from)?;
                drop(self.sessions.close(id));
                let left = session.release(terminate).await;
                let rows = [Row::new(["session".to_owned(), id.to_string()]).value("detached"), Row::new(["program"]).value(left)];
                Ok(rows.into_iter().chain(listener(&session)).collect())
            }
        }
    }

    #[tool(
        description = concat!(
            "List or edit source, function, and data breakpoints and exception filters. A call with no edits lists breakpoint states and stop counts ",
            "and the armed exception filters with their states. Conditions, hit counts, logpoints, and function and data breakpoints require adapter support",
        ),
        annotations(destructive_hint = false, idempotent_hint = true, open_world_hint = false)
    )]
    async fn breakpoints(&self, Parameters(edit): Parameters<Edit>) -> Answer {
        self.within(edit.session, Called::Breakpoints(edit.clone()), async |session| breakpoints::edit(&session, edit).await).await
    }

    #[tool(
        description = concat!(
            "Continue, step, run until or jump to a line, run a frame again, or pause, then answer the next stop or the exit; ",
            "wait answers the stop held or waits for one, and a wait that ends first answers the program running",
        ),
        annotations(destructive_hint = false, open_world_hint = false)
    )]
    async fn resume(&self, Parameters(resume): Parameters<Resume>, Extension(progress): Extension<Progress>, cancelled: CancellationToken) -> Answer {
        self.within(resume.session, Called::Resume(resume.clone()), async |session| stops::resume(&session, resume, &progress, &cancelled).await).await
    }

    #[tool(
        description = concat!(
            "Read the stopped program: frames, scopes and their values, children of a value, threads, modules with their symbol status, ",
            "loaded sources and their text, the exception, or output",
        ),
        annotations(read_only_hint = true, idempotent_hint = true, open_world_hint = false)
    )]
    async fn read(&self, Parameters(read): Parameters<Read>) -> Answer { self.within(read.session, Called::Read(read.clone()), async |session| inspection::read(&session, read).await).await }

    #[tool(
        description = "Evaluate an expression in a frame, run a debugger console command, or set a variable or expression to value, and answer the result and what the program printed",
        annotations(open_world_hint = false)
    )]
    async fn evaluate(&self, Parameters(evaluate): Parameters<Evaluate>, cancelled: CancellationToken) -> Answer {
        self.within(evaluate.session, Called::Evaluate(evaluate.clone()), async |session| {
            cancelled.run_until_cancelled(inspection::evaluate(&session, evaluate)).await.unwrap_or(Err(Retry::Cancelled.into()))
        })
        .await
    }

    async fn start(&self, id: SessionId, called: Called, start: Start<Opened>, kept: Option<Registry>, progress: &Progress, cancelled: &CancellationToken) -> Answer {
        let waited = Duration::from_secs(start.wait_seconds);
        let target = start.target.clone();
        let opened = async {
            let registry = match &kept {
                Some(before) => before.renewed(start.language).await?,
                None => Registry::of(start.language, &start.breakpoints, start.exceptions.clone()).await?,
            };
            Session::open(id, start, &self.folder, registry, &self.tracker).await.map_err(|source| {
                let holder = self
                    .sessions
                    .list()
                    .into_iter()
                    .find(|(other, session)| *other != id && matches!((&session.start.target, &target), (Opened::Attach(held), Opened::Attach(given)) if held == given));
                match holder {
                    Some((holder, _)) => DerangError::Held { holder, source: Box::new(source) },
                    None => source,
                }
            })
        };
        let opened = cancelled.run_until_cancelled(opened).await.unwrap_or(Err(Retry::Cancelled.into()));
        let (session, adapter) = opened.map_err(|source| DerangError::Session { session: id, called: Box::new(called), source: Box::new(source) })?;
        self.sessions.hold(id, session.clone());
        stops::settle(&session, None, waited, progress, cancelled).await;
        let system = session.read(|held| held.system.clone());
        let found = matches!(session.start.target, Opened::Launch(Launch { program: _, args: _, env: _, python: None }));
        let interpreter = system.as_ref().filter(|_| found).map(|info| Row::new(["python"]).value(&info.process.executable).facts([&info.python.version]));
        let tracer = system.as_ref().filter(|info| !info.pydevd.using_cython).map(|_| Row::new(["tracer"]).value("pure python"));
        let opening = iter::once(Row::new(["session"]).value(id)).chain(adapter).chain(interpreter).chain(tracer).chain(listener(&session));
        let rebound = kept.map_or_default(|before| session.read(|held| held.registry.rebound(&before)));
        Ok(opening.chain(stops::snapshot(&session).await).chain(rebound).collect())
    }

    async fn within(&self, id: SessionId, called: Called, call: impl AsyncFnOnce(Session) -> Result<Vec<Row>, DerangError>) -> Answer {
        let session = self.sessions.get(id).map_err(DerangError::from)?;
        let events = stops::notices(&session);
        let rows = call(session).await.map_err(|source| DerangError::Session { session: id, called: Box::new(called), source: Box::new(source) })?;
        Ok(events.into_iter().chain(rows).collect())
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn listener(session: &Session) -> Option<Row> { session.listener().map(|address| Row::new(["listener"]).value(address)) }
