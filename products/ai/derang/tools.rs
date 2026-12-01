use core::time::Duration;
use std::collections::BTreeMap;
use std::sync::Arc;
use std::sync::nonpoison::Mutex;

use camino::{Utf8Path, Utf8PathBuf};
use rasm_mcp::{McpError, Routers, Server};
use rmcp::handler::server::wrapper::Parameters;
use rmcp::{tool, tool_router};
use schemars::JsonSchema;
use serde::Deserialize;
use strum::VariantArray as _;
use tokio_util::task::TaskTracker;
use uuid::Uuid;

use crate::adapter::{Adapter, Attach, Environment, Language, Launch, Liveness, Target, is_source};
use crate::session::{Action, Edit, FunctionSpec, Registry, Request, Session, Spec, source_is_newer};
use crate::{DerangError, report};

// --- [TYPES] ---------------------------------------------------------------------------

type Answer = Result<String, String>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const FIRST_WAIT: u64 = 10;
const STEP_WAIT: u64 = 30;
const WAIT: u64 = 60;
const LONGEST: u64 = 600;
const UNSET_TMPDIR: &str = "/tmp/";
const LAUNCH: &str = concat!(
    "Start a program under its language's debugger and answer its session id, then its first stop, its exit, or that it runs. ",
    "Breakpoints, function breakpoints, and exception filters given here bind before the program runs.",
);
const ATTACH: &str = concat!(
    "Attach to a running process by pid, to a listening debug server by address (debugpy.listen, a Node inspector), or to a CDP websocket, and answer the session id and the state. ",
    "The adapter comes from the caller's project, and facts of the target (TMPDIR, its CoreCLR pipes) from the target.",
);
const BREAKPOINTS: &str = concat!(
    "Add, remove, or replace breakpoints: line breakpoints by line or by the line's text (statement), function breakpoints, and exception filters. ",
    "Conditions, hit counts, and logpoints are refused where the adapter does not declare them. Answers every breakpoint, whether it bound, and its stops.",
);
const DETACH: &str = concat!(
    "End a session: clear every breakpoint, continue a stopped program, let it go or end it with terminate, ",
    "and answer the process state the kernel reports, resuming a process the adapter left stopped.",
);

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Deserialize, JsonSchema)]
pub(crate) struct LaunchRequest {
    pub(crate) language: Language,
    #[serde(flatten)]
    pub(crate) launch: Launch,
    #[schemars(description = "Breakpoints bound before the program runs")]
    #[serde(default)]
    pub(crate) breakpoints: Vec<Spec>,
    #[schemars(description = "Function breakpoints bound before the program runs")]
    #[serde(default)]
    pub(crate) functions: Vec<FunctionSpec>,
    #[schemars(description = "Exception filters of the adapter (debugpy: raised, uncaught, userUnhandled; js-debug: all, uncaught; lldb: cpp_throw, cpp_catch, objc_throw, rust_panic)")]
    #[serde(default)]
    pub(crate) exceptions: Vec<String>,
    #[schemars(description = "Seconds to wait for a first stop or the exit before answering, 0 to 600, default 10")]
    pub(crate) wait_seconds: Option<u64>,
}

#[derive(Debug, Clone, Deserialize, JsonSchema)]
pub(crate) struct AttachRequest {
    pub(crate) language: Language,
    #[serde(flatten)]
    pub(crate) attach: Attach,
    #[serde(default)]
    pub(crate) breakpoints: Vec<Spec>,
    #[serde(default)]
    pub(crate) functions: Vec<FunctionSpec>,
    #[serde(default)]
    pub(crate) exceptions: Vec<String>,
    #[schemars(description = "Seconds to wait for a stop before answering, default 0")]
    pub(crate) wait_seconds: Option<u64>,
}

#[derive(Debug, Clone, Deserialize, JsonSchema)]
pub(crate) struct Location {
    #[schemars(with = "String")]
    pub(crate) file: Utf8PathBuf,
    pub(crate) line: u32,
}

#[derive(Debug, Clone, Deserialize, JsonSchema)]
pub(crate) struct BreakpointsRequest {
    #[schemars(description = "Session id launch or attach answered")]
    pub(crate) session: String,
    #[serde(default)]
    pub(crate) add: Vec<Spec>,
    #[serde(default)]
    pub(crate) remove: Vec<Location>,
    #[schemars(description = "Replaces every function breakpoint")]
    pub(crate) functions: Option<Vec<FunctionSpec>>,
    #[schemars(description = "Replaces the exception filters")]
    pub(crate) exceptions: Option<Vec<String>>,
    #[schemars(description = "Removes every breakpoint before the rest of the call")]
    #[serde(default)]
    pub(crate) clear: bool,
}

#[derive(Debug, Clone, Deserialize, JsonSchema)]
pub(crate) struct ResumeRequest {
    pub(crate) session: String,
    pub(crate) action: Action,
    pub(crate) thread: Option<i64>,
    #[schemars(description = "Program of the session: 0 the root, higher its children; defaults to the one that stopped")]
    pub(crate) target: Option<usize>,
    #[schemars(description = "Seconds to wait for the next stop or the exit, default 30")]
    pub(crate) wait_seconds: Option<u64>,
}

#[derive(Debug, Clone, Deserialize, JsonSchema)]
pub(crate) struct PauseRequest {
    pub(crate) session: String,
    pub(crate) thread: Option<i64>,
    pub(crate) target: Option<usize>,
}

#[derive(Debug, Clone, Deserialize, JsonSchema)]
pub(crate) struct WaitRequest {
    pub(crate) session: String,
    #[schemars(description = "Seconds to wait for a stop or the exit, 0 for the state now, default 60")]
    pub(crate) wait_seconds: Option<u64>,
}

#[derive(Debug, Clone, Deserialize, JsonSchema)]
pub(crate) struct ReadRequest {
    pub(crate) session: String,
    #[schemars(description = "A value's ref from a snapshot or an earlier read, to list its children")]
    pub(crate) reference: Option<i64>,
    #[schemars(description = "Frame index of the stopped thread, 0 the top")]
    pub(crate) frame: Option<usize>,
    pub(crate) start: Option<i64>,
    pub(crate) count: Option<i64>,
    pub(crate) target: Option<usize>,
}

#[derive(Debug, Clone, Deserialize, JsonSchema)]
pub(crate) struct EvaluateRequest {
    pub(crate) session: String,
    pub(crate) expression: String,
    pub(crate) frame: Option<usize>,
    pub(crate) target: Option<usize>,
}

#[derive(Debug, Clone, Deserialize, JsonSchema)]
pub(crate) struct CommandRequest {
    pub(crate) session: String,
    #[schemars(description = "Debugger console command: an lldb command for C, C++, Rust, and Swift (process handle, memory read, image lookup), a console line for the other adapters")]
    pub(crate) command: String,
    pub(crate) target: Option<usize>,
}

#[derive(Debug, Clone, Deserialize, JsonSchema)]
pub(crate) struct AssignRequest {
    pub(crate) session: String,
    #[schemars(description = "Variable name, or an expression for adapters that set expressions")]
    pub(crate) name: String,
    pub(crate) value: String,
    #[schemars(description = "Ref of the scope or value that holds the variable")]
    pub(crate) reference: Option<i64>,
    pub(crate) frame: Option<usize>,
    pub(crate) target: Option<usize>,
}

#[derive(Debug, Clone, Deserialize, JsonSchema)]
pub(crate) struct OutputRequest {
    pub(crate) session: String,
    #[schemars(description = "Line number to read from, the next value of the last read; 0 for the oldest kept")]
    #[serde(default)]
    pub(crate) since: u64,
}

#[derive(Debug, Clone, Deserialize, JsonSchema)]
pub(crate) struct DetachRequest {
    pub(crate) session: String,
    #[schemars(description = "End the program in place of leaving it running; launched programs end by default")]
    #[serde(default)]
    pub(crate) terminate: bool,
}

#[derive(Debug, Clone, Deserialize, JsonSchema)]
pub(crate) struct AdaptersRequest {
    #[schemars(with = "Option<String>", description = "Folder whose project environment resolves the adapters; the server's own folder when absent")]
    pub(crate) folder: Option<Utf8PathBuf>,
}

// --- [SERVICES] ------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub(crate) struct Derang {
    tracker: TaskTracker,
    folder: Utf8PathBuf,
    sessions: Arc<Mutex<BTreeMap<String, Session>>>,
}

impl Server for Derang {}

#[tool_router(vis = "pub(crate)")]
impl Derang {
    pub(crate) fn build(routers: &Routers<Self>, tracker: TaskTracker, folder: Utf8PathBuf) -> Result<Self, McpError> {
        routers.tools(Self::tool_router())?;
        Ok(Self { tracker, folder, sessions: Arc::default() })
    }

    #[tool(description = LAUNCH)]
    async fn launch(&self, Parameters(request): Parameters<LaunchRequest>) -> Answer { told(self.launched(request).await) }

    #[tool(description = ATTACH)]
    async fn attach(&self, Parameters(request): Parameters<AttachRequest>) -> Answer { told(self.attached(request).await) }

    #[tool(description = BREAKPOINTS)]
    async fn breakpoints(&self, Parameters(request): Parameters<BreakpointsRequest>) -> Answer {
        let BreakpointsRequest { session, add, remove, functions, exceptions, clear } = request;
        told(
            async {
                let held = self.held(&session)?;
                let edit = Edit { add, remove: remove.into_iter().map(|Location { file, line }| (file, line)).collect(), functions, exceptions, clear };
                let registry = held.breakpoints(edit).await?;
                Ok(report::registry(&registry, &held.filters()))
            }
            .await,
        )
    }

    #[tool(description = "Continue, step over (next), step into, or step out, then wait for the next stop or the exit and answer it")]
    async fn resume(&self, Parameters(request): Parameters<ResumeRequest>) -> Answer {
        told(
            async {
                let held = self.held(&request.session)?;
                let after = held.control(request.action, request.thread, request.target).await?;
                Ok(report::snapshot(&held.wait_for_next(after, seconds(request.wait_seconds, STEP_WAIT)).await))
            }
            .await,
        )
    }

    #[tool(description = "Pause a running program. Answers its stop, or an error when the adapter took the pause and the program never stopped in a frame of its own")]
    async fn pause(&self, Parameters(request): Parameters<PauseRequest>) -> Answer {
        told(async { Ok(report::snapshot(&self.held(&request.session)?.pause(request.thread, request.target).await?)) }.await)
    }

    #[tool(description = "Answer the stop the session holds, or wait for the next stop (breakpoint, step, signal, exception, pause) or the exit; 0 seconds answers the state now")]
    async fn wait(&self, Parameters(request): Parameters<WaitRequest>) -> Answer {
        told(async { Ok(report::snapshot(&self.held(&request.session)?.settle(seconds(request.wait_seconds, WAIT)).await)) }.await)
    }

    #[tool(description = "Read the stopped program: frames and every scope of a frame, or the children of one value by its ref")]
    async fn read(&self, Parameters(request): Parameters<ReadRequest>) -> Answer {
        told(async { Ok(report::reading(&self.held(&request.session)?.read(request.reference, request.frame, (request.start, request.count), request.target).await?)) }.await)
    }

    #[tool(description = "Evaluate an expression in a frame of the stopped program")]
    async fn evaluate(&self, Parameters(request): Parameters<EvaluateRequest>) -> Answer {
        told(async { Ok(report::evaluated(&self.held(&request.session)?.evaluate(&request.expression, request.frame, false, request.target).await?)) }.await)
    }

    #[tool(description = "Run a debugger console command in the session and answer what it printed")]
    async fn command(&self, Parameters(request): Parameters<CommandRequest>) -> Answer {
        told(async { Ok(report::evaluated(&self.held(&request.session)?.evaluate(&request.command, None, true, request.target).await?)) }.await)
    }

    #[tool(description = "Set a variable or an expression of the stopped program to a new value")]
    async fn assign(&self, Parameters(request): Parameters<AssignRequest>) -> Answer {
        told(async { Ok(report::evaluated(&self.held(&request.session)?.assign(&request.name, &request.value, request.reference, request.frame, request.target).await?)) }.await)
    }

    #[tool(description = "Read the program's output and the adapter's own lines from a line number on")]
    fn output(&self, Parameters(request): Parameters<OutputRequest>) -> Answer { told(self.held(&request.session).map(|held| report::lines(&held.output(request.since)))) }

    #[tool(description = DETACH)]
    async fn detach(&self, Parameters(request): Parameters<DetachRequest>) -> Answer {
        told(
            async {
                let held = self.sessions.with_mut(|sessions| sessions.remove(&request.session)).ok_or(DerangError::Absent)?;
                Ok(report::released(&held.release(request.terminate).await))
            }
            .await,
        )
    }

    #[tool(description = "Resolve each language's adapter in a folder's project environment, and answer the program each would run or what is missing")]
    async fn adapters(&self, Parameters(request): Parameters<AdaptersRequest>) -> Answer {
        told(
            async {
                let folder = request.folder.unwrap_or_else(|| self.folder.clone());
                let environment = Environment::of(&folder).await?;
                let mut lines = Vec::new();
                for language in Language::VARIANTS {
                    let probe = Launch { program: Some(folder.join("probe")), ..Launch::default() };
                    lines.push(match Adapter::for_launch(*language, &probe, environment.clone()).await {
                        Ok(adapter) => format!("{language}: {} {}", adapter.program.as_deref().map_or_else(String::new, ToString::to_string), adapter.arguments.join(" ")),
                        Err(error) => format!("{language}: {error}"),
                    });
                }
                Ok(lines.join("\n"))
            }
            .await,
        )
    }

    fn held(&self, session: &str) -> Result<Session, DerangError> { self.sessions.with_mut(|sessions| sessions.get(session).cloned()).ok_or(DerangError::Absent) }

    fn opened(&self, session: Session, answer: &str) -> String {
        let id = Uuid::new_v4().simple().to_string();
        self.sessions.with_mut(|sessions| sessions.insert(id.clone(), session));
        format!("session: {id}\n{answer}")
    }

    async fn launched(&self, request: LaunchRequest) -> Result<String, DerangError> {
        let LaunchRequest { language, launch, breakpoints, functions, exceptions, wait_seconds } = request;
        if let Some(program) = &launch.program {
            fs_err::exists(program).unwrap_or_default().then_some(()).ok_or_else(|| DerangError::NoProgram { program: program.clone() })?;
            (!is_source(program) || matches!(language, Language::Python | Language::Javascript)).then_some(()).ok_or_else(|| DerangError::SourceProgram { program: program.clone() })?;
        }
        let registry = Registry::of(breakpoints, functions, exceptions)?;
        if let (Some(program), Language::Cpp | Language::Rust | Language::Swift | Language::Dotnet) = (&launch.program, language)
            && let Some(changed) = source_is_newer(program, &registry.files())
        {
            return Err(DerangError::Stale { program: program.clone(), changed });
        }
        let folder = launch.cwd.clone().or_else(|| launch.program.as_deref().and_then(Utf8Path::parent).map(Utf8Path::to_owned)).unwrap_or_else(|| self.folder.clone());
        let environment = Environment::of(&folder).await?.beside(&Environment::of(&self.folder).await?);
        let adapter = Adapter::for_launch(language, &launch, environment).await?;
        let configuration = adapter.launch(&launch)?;
        let session = Session::open(adapter, Request::Launch, configuration, registry, &self.tracker).await?;
        let answer = report::snapshot(&session.settle(seconds(wait_seconds, FIRST_WAIT)).await);
        Ok(self.opened(session, &answer))
    }

    async fn attached(&self, request: AttachRequest) -> Result<String, DerangError> {
        let AttachRequest { language, attach, breakpoints, functions, exceptions, wait_seconds } = request;
        let target = attach.pid.map(Target::read);
        if let (Some(pid), Some(Target { liveness: Liveness::Gone, .. })) = (attach.pid, &target) {
            return Err(DerangError::NoProcess { pid });
        }
        let folder = attach.cwd.clone().or_else(|| target.as_ref().and_then(|held| held.folder.clone())).unwrap_or_else(|| self.folder.clone());
        let mut environment = Environment::of(&folder).await?.beside(&Environment::of(&self.folder).await?);
        if let (Language::Dotnet, Some(pid), Some(held)) = (language, attach.pid, &target) {
            let temporary = held.variables.get("TMPDIR").map_or_else(|| Utf8PathBuf::from(UNSET_TMPDIR), Utf8PathBuf::from);
            let marker = format!("clr-debug-pipe-{pid}-");
            let piped = fs_err::read_dir(&temporary).is_ok_and(|entries| entries.filter_map(Result::ok).any(|entry| entry.file_name().to_str().is_some_and(|name| name.starts_with(&marker))));
            piped.then_some(()).ok_or_else(|| DerangError::Pipe { pid, folder: temporary.clone() })?;
            environment.variables.insert("TMPDIR".into(), temporary.as_str().into());
        }
        let adapter = Adapter::for_attach(language, &attach, environment, target.as_ref()).await?;
        let configuration = adapter.attach(&attach);
        let registry = Registry::of(breakpoints, functions, exceptions)?;
        let session = Session::open(adapter, Request::Attach { pid: attach.pid }, configuration, registry, &self.tracker).await?;
        session.after_attach().await?;
        let answer = report::snapshot(&session.settle(seconds(wait_seconds, 0)).await);
        Ok(self.opened(session, &answer))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn told(result: Result<String, DerangError>) -> Answer { result.map_err(|error| error.to_string()) }

const fn seconds(asked: Option<u64>, default: u64) -> Duration {
    let chosen = match asked {
        Some(asked) => asked,
        None => default,
    };
    Duration::from_secs(if chosen > LONGEST { LONGEST } else { chosen })
}
