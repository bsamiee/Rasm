use core::iter;
use core::net::SocketAddr;
use core::num::NonZero;
use core::ops::Not;
use core::time::Duration;
use std::collections::BTreeMap;
use std::sync::Arc;

use camino::Utf8PathBuf;
use dap_types::DataBreakpointAccessType;
use jiff::SignedDuration;
use rasm_mcp::{Call, Handle as _, Handles, Progress, Report, RouterError, Routers, Row, Server, ToolError};
use rmcp::handler::server::common::Extension;
use rmcp::handler::server::wrapper::Parameters;
use rmcp::{tool, tool_router};
use schemars::JsonSchema;
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use serde_with::skip_serializing_none;
use tokio_util::sync::CancellationToken;
use tokio_util::task::TaskTracker;
use uuid::Uuid;

use crate::adapter::Language;
use crate::session::breakpoints::{self, Registry};
use crate::session::{Session, inspection, stops};
use crate::uxp::DeveloperTools;
use crate::{DerangError, Fault};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "lowercase")]
pub(crate) enum Ending {
    #[default]
    #[schemars(description = "Leave an attached program running")]
    Detach,
    #[schemars(description = "End an attached program in place of leaving it running")]
    Terminate,
}

#[derive(Debug, Clone, Copy)]
enum Notices {
    Shown,
    Withheld,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "lowercase")]
pub(crate) enum Context {
    #[default]
    Watch,
    #[schemars(description = "Run a debugger console command: an lldb command for C, C++, Rust, and Swift (process handle, memory read, image lookup), a console line for the other adapters")]
    Repl,
    #[schemars(description = "Evaluate an expression to its whole value, which watch answers as the adapter's shortened preview")]
    Clipboard,
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "lowercase")]
pub(crate) enum Thread {
    #[schemars(description = "Every thread of the program")]
    All,
    #[serde(untagged)]
    Id(i64),
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const RETENTION: SignedDuration = SignedDuration::from_hours(4);

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize, JsonSchema, derive_more::Display, derive_more::From)]
#[schemars(description = "Session id that session launch or attach answered")]
pub(crate) struct SessionId(Uuid);

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(untagged)]
pub(crate) enum BreakpointSpec {
    Number {
        #[serde(flatten)]
        source: BreakpointSource,
        line: u32,
        #[schemars(description = "Column of one function or lambda among several on the line, for JavaScript and C#; native and Python lambdas stop by line alone")]
        column: Option<u32>,
    },
    Statement {
        #[serde(flatten)]
        source: BreakpointSource,
        #[schemars(description = "Text of the line to stop on, or a distinctive part of it, matched against the file as it is now")]
        statement: String,
        #[schemars(description = "Occurrence of statement nearest this line wins when the text occurs more than once")]
        near: Option<u32>,
    },
    Function {
        #[schemars(description = "Function to stop on entering, named as the adapter resolves it")]
        function: String,
        #[serde(flatten)]
        trigger: Trigger,
    },
    Data {
        #[schemars(description = "Variable whose memory to watch from a stop (breakpoints.add only); stops the program on access")]
        watch: String,
        #[schemars(description = "Ref of the scope or structured value holding watch")]
        reference: u64,
        #[schemars(description = "Access that stops the program; the adapter's default when absent")]
        access: Option<DataBreakpointAccessType>,
        #[serde(flatten)]
        trigger: Trigger,
    },
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub(crate) struct BreakpointSource {
    #[schemars(description = "Absolute source path, or a source a frame or sources row names by URL or angle-bracket name (<string>, <node_internals>/main.js), which takes line alone")]
    pub(crate) file: String,
    #[schemars(description = "Logpoint: print this message, {expression} interpolated, in place of stopping")]
    pub(crate) log: Option<String>,
    #[serde(flatten)]
    pub(crate) trigger: Trigger,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub(crate) struct Trigger {
    #[schemars(description = "Stop only when this expression is true")]
    pub(crate) condition: Option<String>,
    #[schemars(description = "Stop on this hit count in the adapter's own syntax: an expression such as >=5 or %2 for debugpy, js-debug, and CodeLLDB, a count for lldb-dap and DNCDbg")]
    pub(crate) hit: Option<String>,
}

impl BreakpointSpec {
    pub(crate) const fn source(&self) -> Option<&BreakpointSource> {
        match self {
            Self::Number { source, .. } | Self::Statement { source, .. } => Some(source),
            Self::Data { .. } | Self::Function { .. } => None,
        }
    }

    pub(crate) const fn trigger(&self) -> &Trigger {
        match self {
            Self::Number { source: BreakpointSource { trigger, .. }, .. }
            | Self::Statement { source: BreakpointSource { trigger, .. }, .. }
            | Self::Function { trigger, .. }
            | Self::Data { trigger, .. } => trigger,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
pub(crate) struct ExceptionFilter {
    #[schemars(description = "Exception filter the adapter declares, as breakpoints lists them")]
    pub(crate) filter: String,
    #[schemars(description = "Stop only when this expression is true for the exception, or for Python only for this exception type, as ZeroDivisionError")]
    pub(crate) condition: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub(crate) struct Location {
    #[schemars(description = "Absolute source path, or for Python a source name in angle brackets")]
    pub(crate) file: String,
    pub(crate) line: u32,
}

#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
pub(crate) struct Start<T, L = Language> {
    #[schemars(description = "Language debugged, read from the target when absent; give it with address, or for one of several runtimes a process holds")]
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
    #[schemars(description = "Source or function breakpoints to bind before execution; add data breakpoints after the first stop")]
    pub(crate) breakpoints: Vec<BreakpointSpec>,
    #[schemars(description = "Exception filters to arm; the adapter's defaults when absent")]
    pub(crate) exceptions: Option<Vec<ExceptionFilter>>,
    #[schemars(range(max = 300), description = "Seconds to wait for a stop or the exit; 10 for launch and 0 for attach when absent")]
    pub(crate) wait_seconds: Option<u64>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema, strum::IntoStaticStr, derive_more::Display)]
#[serde(rename_all = "lowercase")]
#[strum(serialize_all = "lowercase")]
pub(crate) enum LaunchTarget {
    #[schemars(description = "Program to run: a script, a built binary, a DLL, or a bundle; absolute")]
    Program(#[schemars(with = "String")] Utf8PathBuf),
    #[schemars(description = "Python: run this module in place of a program")]
    Module(String),
    #[schemars(description = "Python: pytest node id run by python, else uv's interpreter for cwd or the test's folder, stopping where it fails; a test outside its uv project takes it as cwd")]
    Test(String),
    #[schemars(description = "JavaScript: open this URL in a browser js-debug starts")]
    Url(String),
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub(crate) struct Launch {
    #[serde(flatten)]
    pub(crate) program: LaunchTarget,
    #[serde(default)]
    pub(crate) args: Vec<String>,
    #[serde(default)]
    #[schemars(description = "Variables laid over the project's environment")]
    pub(crate) env: BTreeMap<String, String>,
    #[schemars(with = "Option<String>", description = "Python: interpreter to run; uv's choice for the program's folder, or for a script its metadata, when absent")]
    pub(crate) python: Option<Utf8PathBuf>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema, strum::IntoStaticStr, derive_more::Display)]
#[serde(rename_all = "lowercase")]
#[strum(serialize_all = "lowercase")]
pub(crate) enum AttachTarget {
    #[display("pid {_0}")]
    Pid(u32),
    #[schemars(description = "host:port of a debug adapter (debugpy, lldb-dap or CodeLLDB), Node inspector, or Chrome DevTools with settings type pwa-chrome")]
    Address(SocketAddr),
    #[schemars(description = "JavaScript: a Node-compatible inspector WebSocket URL (Node, workerd)")]
    Websocket(String),
    #[schemars(description = "JavaScript: UXP plug-in build folder or .idjs or .psjs script, loaded through UXP Developer Tools and unloaded when the session ends")]
    Uxp(#[schemars(with = "String")] Utf8PathBuf),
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

#[derive(Debug, Clone, PartialEq, Eq, derive_more::Display, derive_more::From)]
pub(crate) enum Target {
    #[display("{}", _0.program)]
    Launch(Launch),
    Attach(AttachTarget),
}

#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
#[serde(tag = "action", rename_all = "lowercase")]
#[schemars(extend("type" = "object"))]
pub(crate) enum Lifecycle {
    List,
    Launch(Start<Launch, Option<Language>>),
    Attach(Start<AttachTarget, Option<Language>>),
    #[schemars(description = "Launch or attach the session again as first started, its id and breakpoints kept, after a rebuild")]
    Restart {
        session: SessionId,
    },
    #[schemars(description = "Clear every breakpoint, then end a launched program or let an attached one run")]
    Detach {
        session: SessionId,
        #[serde(default)]
        ending: Ending,
    },
}

#[derive(Debug, Deserialize, JsonSchema)]
pub(crate) struct Edit {
    pub(crate) session: SessionId,
    #[serde(default)]
    pub(crate) add: Vec<BreakpointSpec>,
    #[serde(default)]
    #[schemars(description = "Breakpoints to remove, named as their rows print them")]
    pub(crate) remove: Vec<String>,
    #[schemars(description = "Replaces the armed exception filters")]
    pub(crate) exceptions: Option<Vec<ExceptionFilter>>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(tag = "action", rename_all = "snake_case")]
pub(crate) enum Action {
    Wait,
    Continue,
    Next,
    StepIn {
        #[schemars(description = "Call on the line to step into, by the label the adapter's step-in targets give it; the first call when absent")]
        into: Option<String>,
    },
    StepOut,
    Pause,
    Until(Location),
    #[schemars(description = "Move the stopped thread to this line without running the code between")]
    Goto(Location),
    RestartFrame {
        #[serde(default)]
        #[schemars(description = "Frame index to run again from its start, 0 the top")]
        frame: usize,
    },
}

#[skip_serializing_none]
#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
pub(crate) struct Resume {
    #[serde(flatten)]
    pub(crate) action: Action,
    pub(crate) session: SessionId,
    pub(crate) thread: Option<i64> = None,
    #[serde(default, skip_serializing_if = "Not::not")]
    #[schemars(description = "C#: keep every other thread stopped while this one runs")]
    pub(crate) alone: bool = false,
    pub(crate) program: Option<usize> = None,
    #[schemars(range(max = 300), description = "Seconds to wait for the next stop or the exit, 30 when absent")]
    pub(crate) wait_seconds: Option<u64> = None,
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
        #[schemars(description = "Zero-based child offset, counting elements alone in arrays an adapter pages")]
        start: Option<u64> = None,
        #[schemars(description = "Maximum children to return, 0 reading to the end; absent reads one page of arrays an adapter pages and every child elsewhere")]
        count: Option<u64> = None,
        #[schemars(description = "Levels of children read below the value, 1 when absent")]
        depth: Option<NonZero<u8>> = None,
    },
    Threads,
    Modules {
        #[schemars(description = "Text a module name holds")]
        name: Option<String> = None,
    },
    Sources,
    Source {
        #[schemars(description = "Source ref a frame or sources row names")]
        reference: u64,
    },
    Exception {
        thread: Option<i64> = None,
    },
    #[schemars(description = "Program output and adapter lines")]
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

impl Evaluate {
    pub(crate) fn call(&self, expression: &str) -> Call { Call::new(Derang::evaluate_tool_attr, &Self { expression: expression.to_owned(), ..self.clone() }) }
}

// --- [SERVICES] ------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub(crate) struct Derang {
    folder: Utf8PathBuf,
    sessions: Arc<Handles<SessionId, Session>>,
    tracker: TaskTracker,
    tools: DeveloperTools,
}

impl Server for Derang {
    type Error = RouterError;

    async fn drain(&self) { self.sessions.drain().for_each(drop); }
}

#[tool_router(vis = "pub(crate)")]
impl Derang {
    pub(crate) fn build(routers: &Routers<Self>, folder: Utf8PathBuf) -> Result<Self, RouterError> {
        routers.tools(Self::tool_router())?;
        Ok(Self { folder, sessions: Handles::new(RETENTION, routers.tracker()), tracker: routers.tracker(), tools: DeveloperTools::new(dirs::config_dir()) })
    }

    #[tool(
        description = format!(
            "Launch, attach, list, restart, or detach debug sessions. Launch and attach answer a session id every later call names, then its first stop, its exit, or that it runs; \
            breakpoints given here bind before the program runs. A session idle for {RETENTION:#} ends, and a restart of this server ends every session"
        ),
        annotations(open_world_hint = false)
    )]
    async fn session(&self, Parameters(lifecycle): Parameters<Lifecycle>, Extension(progress): Extension<Progress>, cancelled: CancellationToken) -> Result<Report, ToolError<DerangError>> {
        match lifecycle {
            Lifecycle::List => {
                let listed = self.sessions.list();
                let rows = listed
                    .iter()
                    .map(|(id, session)| Row::new([format_args!("session {id}")]).value(session.start.language).facts([&session.start.target]).facts([session.read(|held| held.phase.to_string())]));
                Ok(rows.chain(listed.is_empty().then(|| Row::new(["sessions"]).value("none"))).collect())
            }
            Lifecycle::Launch(asked) => self.start(SessionId::mint(), asked, None, &progress, &cancelled).await,
            Lifecycle::Attach(asked) => self.start(SessionId::mint(), asked, None, &progress, &cancelled).await,
            Lifecycle::Restart { session: id } => {
                let session = self.sessions.get(id).map_err(DerangError::from)?;
                let kept = session.read(|held| held.registry.clone());
                session.release(Ending::Detach).await;
                let started = session.start.clone();
                let asked = Start { language: Some(started.language), ..started };
                self.start(id, asked, Some(kept), &progress, &cancelled).await
            }
            Lifecycle::Detach { session: id, ending } => {
                let session = self.sessions.get(id).map_err(DerangError::from)?;
                drop(self.sessions.close(id));
                let outcome = session.release(ending).await;
                let rows = [Row::new([format_args!("session {id}")]).value("detached"), Row::new(["program"]).value(outcome)];
                Ok(rows.into_iter().chain(session.listener()).collect())
            }
        }
    }

    #[tool(
        description = "List or edit source, function, and data breakpoints and exception filters; a call with no edits lists their states and stop counts. \
            Conditions, hit counts, logpoints, function and data breakpoints require adapter support",
        annotations(destructive_hint = false, idempotent_hint = true, open_world_hint = false)
    )]
    async fn breakpoints(&self, Parameters(edit): Parameters<Edit>) -> Result<Report, ToolError<DerangError>> {
        self.within(edit.session, None, Notices::Shown, async |session| breakpoints::edit(&session, edit).await).await
    }

    #[tool(
        description = "Continue, step, run until or jump to a line, rerun a frame, or pause, then answer the next stop, the exit, or that the program runs; wait answers the stop held or the next",
        annotations(destructive_hint = false, open_world_hint = false)
    )]
    async fn resume(&self, Parameters(resume): Parameters<Resume>, Extension(progress): Extension<Progress>) -> Result<Report, ToolError<DerangError>> {
        self.within(resume.session, resume.program, Notices::Shown, async |session| stops::resume(&session, resume, &progress).await).await
    }

    #[tool(
        description = "Read the stopped program: frames, scopes and their values, children of a value, threads, modules with symbol status, loaded sources and their text, the exception, or output",
        annotations(read_only_hint = true, idempotent_hint = true, open_world_hint = false)
    )]
    async fn read(&self, Parameters(read): Parameters<Read>) -> Result<Report, ToolError<DerangError>> {
        let notices = match read.of {
            Subject::Output { .. } => Notices::Withheld,
            Subject::Frames { .. }
            | Subject::Scopes { .. }
            | Subject::Value { .. }
            | Subject::Threads
            | Subject::Modules { .. }
            | Subject::Sources
            | Subject::Source { .. }
            | Subject::Exception { .. } => Notices::Shown,
        };
        self.within(read.session, read.program, notices, async |session| inspection::read(&session, read).await).await
    }

    #[tool(description = "Evaluate an expression, run a debugger console command, or set a variable, and answer the result and what the program printed", annotations(open_world_hint = false))]
    async fn evaluate(&self, Parameters(evaluate): Parameters<Evaluate>, cancelled: CancellationToken) -> Result<Report, ToolError<DerangError>> {
        self.within(evaluate.session, evaluate.program, Notices::Shown, async |session| {
            cancelled.run_until_cancelled(inspection::evaluate(&session, evaluate)).await.unwrap_or(Err(Fault::Cancelled.into()))
        })
        .await
    }

    async fn start<T>(&self, id: SessionId, asked: Start<T, Option<Language>>, kept: Option<Registry>, progress: &Progress, cancelled: &CancellationToken) -> Result<Report, ToolError<DerangError>>
    where Target: From<T> {
        let unwatched = asked.breakpoints.iter().find_map(|spec| match spec {
            BreakpointSpec::Data { watch, .. } => Some(watch),
            BreakpointSpec::Number { .. } | BreakpointSpec::Statement { .. } | BreakpointSpec::Function { .. } => None,
        });
        unwatched.map_or(Ok(()), |watch| Err(DerangError::from(Fault::Unwatched { watch: watch.clone() })))?;
        let target = Target::from(asked.target);
        let derived = match asked.language {
            Some(language) => Some(language),
            None => Language::of(&target).await?,
        };
        let (language, target) = match derived {
            Some(language) => Ok((language, target)),
            None => Err(DerangError::from(Fault::Language { target: Box::new(target) })),
        }?;
        let start = Start { language, target, ..asked };
        let default = match start.target {
            Target::Launch(_) => 10,
            Target::Attach(_) => 0,
        };
        let waited = Duration::from_secs(start.wait_seconds.unwrap_or(default));
        let holder = self.sessions.list().into_iter().find_map(|(other, session)| (other != id && matches!(start.target, Target::Attach(_)) && session.start.target == start.target).then_some(other));
        let opening = async {
            let registry = match &kept {
                Some(before) => before.renew(start.language).await?,
                None => Registry::of(start.language, &start.breakpoints, start.exceptions.clone()).await?,
            };
            Session::open(id, start, &self.folder, registry, &self.tracker, &self.tools).await.map_err(|source| match holder {
                Some(holder) => DerangError::Held { holder, source: Box::new(source) },
                None => source,
            })
        };
        let opened = cancelled.run_until_cancelled(opening).await.unwrap_or(Err(Fault::Cancelled.into()));
        let (session, adapter) = opened.map_err(|source| DerangError::Session { session: id, program: None, source: Box::new(source) })?;
        let settled = cancelled
            .run_until_cancelled(async {
                stops::settle(&session, None, waited, progress).await;
                stops::snapshot(&session).await
            })
            .await;
        let rows = settled.ok_or_else(|| DerangError::from(Fault::Cancelled))?;
        let head = iter::once(Row::new(["session"]).value(id)).chain(adapter).chain(session.listener());
        let rebound = kept.map_or_default(|before| session.read(|held| held.registry.changes_since(&before)));
        self.sessions.hold(id, session);
        Ok(head.chain(rows).chain(rebound).collect())
    }

    async fn within(&self, id: SessionId, program: Option<usize>, notices: Notices, call: impl AsyncFnOnce(Session) -> Result<Vec<Row>, DerangError>) -> Result<Report, ToolError<DerangError>> {
        let session = self.sessions.get(id).map_err(DerangError::from)?;
        let rows = match notices {
            Notices::Shown => stops::notified(session, call).await.map(Iterator::collect),
            Notices::Withheld => call(session).await.map(|rows| rows.into_iter().collect()),
        };
        Ok(rows.map_err(|source| DerangError::Session { session: id, program, source: Box::new(source) })?)
    }
}
