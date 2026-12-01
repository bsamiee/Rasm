use core::iter;
use core::net::SocketAddr;
use core::time::Duration;
use std::collections::BTreeMap;

use camino::{Utf8Path, Utf8PathBuf};
use rasm_mcp::{Call, McpError, Progress, Report, Routers, Row, Server, ToolError};
use rmcp::handler::server::common::Extension;
use rmcp::handler::server::wrapper::Parameters;
use rmcp::model::{JsonObject, MetaObject, ProgressNotificationParam, Tool};
use rmcp::service::RequestContext;
use rmcp::{RoleServer, tool, tool_router};
use schemars::JsonSchema;
use serde::Deserialize;
use serde_json::{Map, Value};
use tokio::sync::watch;
use tokio_util::sync::CancellationToken;
use tokio_util::task::TaskTracker;

use crate::adapter::{Adapter, Environment, Language, Target};
use crate::session::{Action, Edit, Evaluate, FunctionSpec, Read, Registry, Request, Resume, Seen, Session, Spec};
use crate::{Argument, DerangError, Reason, listed};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Deserialize, JsonSchema, derive_more::Display)]
#[serde(rename_all = "lowercase")]
#[display(rename_all = "lowercase")]
pub(crate) enum Lifecycle {
    #[default]
    #[schemars(description = "Sessions of this handle and the target")]
    List,
    #[schemars(description = "Start program, module, test, or url under its language's debugger")]
    Launch,
    #[schemars(description = "Attach to pid, to a debug adapter listening at address, or to a CDP websocket")]
    Attach,
    #[schemars(description = "Launch or attach the session again as first started, its breakpoints kept, after a rebuild")]
    Restart,
    #[schemars(description = "Clear every breakpoint, then end a launched program or let an attached one run")]
    Detach,
}

type Answer = Result<Report, ToolError<DerangError>>;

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
const RESUME: &str = "Continue, step, or pause, then answer the next stop or the exit; wait answers the stop held or waits for one, and a wait that ends first answers the program running";
const READ: &str = "Read the stopped program: frames, scopes and their values, children of a value, threads, modules with their symbol status, the exception, or output";
const EVALUATE: &str = "Evaluate an expression in a frame, run a debugger console command, or set a variable or expression to value, and answer the result and what the program printed";

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Deserialize, JsonSchema)]
pub(crate) struct Started {
    #[serde(default)]
    pub(crate) action: Lifecycle,
    #[schemars(description = "Session number launch or attach answered; the target session when absent")]
    pub(crate) session: Option<u32>,
    pub(crate) language: Option<Language>,
    #[schemars(with = "Option<String>", description = "Launch: program to run, a script, a built binary, a DLL, or a bundle; absolute")]
    pub(crate) program: Option<Utf8PathBuf>,
    #[serde(default)]
    pub(crate) args: Vec<String>,
    #[schemars(
        with = "Option<String>",
        description = "Working folder whose project gives the environment; launch defaults to the program's folder and runs a test where its Nx test target runs, attach to the target's folder"
    )]
    pub(crate) cwd: Option<Utf8PathBuf>,
    #[schemars(description = "Launch: variables laid over the project's environment")]
    #[serde(default)]
    pub(crate) env: BTreeMap<String, String>,
    #[schemars(description = "Launch, Python: run this module in place of a program")]
    pub(crate) module: Option<String>,
    #[schemars(description = "Launch, Python: one pytest node id; runs in the environment of its Nx test target and stops where the test fails")]
    pub(crate) test: Option<String>,
    #[schemars(with = "Option<String>", description = "Launch, Python: interpreter to run; uv's choice for the program's folder, or for a script its metadata, when absent")]
    pub(crate) python: Option<Utf8PathBuf>,
    #[schemars(description = "Launch, JavaScript: open this URL in a browser js-debug starts")]
    pub(crate) url: Option<String>,
    #[schemars(description = "Attach: process id")]
    pub(crate) pid: Option<u32>,
    #[schemars(description = "Attach: host:port of a debug adapter listening there (debugpy.listen, lldb-dap or CodeLLDB in server mode), or for JavaScript a Node inspector")]
    pub(crate) address: Option<SocketAddr>,
    #[schemars(description = "Attach, JavaScript: a CDP websocket URL (a page, a worker, workerd)")]
    pub(crate) websocket: Option<String>,
    #[schemars(description = "Stop at the first line or instruction, or as soon as the attach completes")]
    #[serde(default)]
    pub(crate) stop_on_entry: bool,
    #[schemars(description = "Launch: follow child processes the program starts")]
    #[serde(default)]
    pub(crate) children: bool,
    #[schemars(description = "Adapter launch or attach keys laid over the generated configuration (initCommands, postRunCommands), a null removing a generated key")]
    #[serde(default)]
    pub(crate) settings: Map<String, Value>,
    #[serde(default)]
    breakpoints: Vec<Spec>,
    #[serde(default)]
    functions: Vec<FunctionSpec>,
    #[schemars(description = "Exception filters of the adapter; its defaults when absent")]
    exceptions: Option<Vec<String>>,
    #[schemars(range(max = 300), description = "Seconds to wait for a stop or the exit; default 10 for launch, 0 for attach")]
    wait_seconds: Option<u64>,
    #[schemars(description = "Detach: end an attached program in place of leaving it running")]
    #[serde(default)]
    terminate: bool,
}

#[derive(Debug, Deserialize)]
struct Hosted {
    specifier: Option<String>,
}

#[derive(Debug, Clone)]
struct Held {
    session: Session,
    language: Language,
    name: String,
    seen: Seen,
    started: Started,
}

#[derive(Debug, Default)]
pub(crate) struct Debugging {
    sessions: BTreeMap<u32, Held>,
    target: Option<u32>,
    opened: u32,
}

impl Debugging {
    fn held(&self, asked: Option<u32>) -> Result<(u32, Held), DerangError> {
        let found = asked.or(self.target).and_then(|key| self.sessions.get(&key).map(|held| (key, held.clone())));
        found.ok_or_else(|| {
            let named = asked.map_or_else(|| "target".to_owned(), |key| key.to_string());
            Reason::Unknown.of(format_args!("session {named}, sessions {}", listed(&self.sessions.keys().collect::<Vec<_>>())))
        })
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
        let mut rows = Vec::new();
        state.send_modify(|debugging| {
            rows.extend(debugging.sessions.iter_mut().flat_map(|(key, held)| {
                let (noticed, seen) = held.session.noticed(*key, &held.seen);
                held.seen = seen;
                noticed
            }));
        });
        core::future::ready(rows)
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
        Parameters(started): Parameters<Started>,
        Extension(state): Extension<watch::Sender<Debugging>>,
        Extension(progress): Extension<Progress>,
        context: RequestContext<RoleServer>,
    ) -> Answer {
        match started.action {
            Lifecycle::List => {
                let debugging = state.borrow();
                let rows = debugging.sessions.iter().map(|(key, held)| {
                    let facts = [Some(held.name.clone()), held.session.state().phase.row(*key).value, (debugging.target == Some(*key)).then(|| "target".to_owned())];
                    Row::new(["session".to_owned(), key.to_string()]).value(held.language).facts(facts.into_iter().flatten())
                });
                Ok(rows.chain(debugging.sessions.is_empty().then(|| Row::new(["sessions"]).value("none"))).collect())
            }
            Lifecycle::Launch | Lifecycle::Attach => self.started(&state, started, None, &progress, &context).await,
            Lifecycle::Restart => {
                let (key, held) = state.borrow().held(started.session)?;
                let kept = held.session.state().registry.reset();
                held.session.release(true).await;
                self.started(&state, held.started, Some((key, kept)), &progress, &context).await
            }
            Lifecycle::Detach => {
                let (key, held) = state.borrow().held(started.session)?;
                state.send_modify(|debugging| {
                    debugging.sessions.remove(&key);
                    debugging.target = debugging.target.filter(|target| *target != key).or_else(|| debugging.sessions.keys().last().copied());
                });
                let left = held.session.release(started.terminate).await;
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
        Parameters(resume): Parameters<Resume>,
        Extension(state): Extension<watch::Sender<Debugging>>,
        Extension(progress): Extension<Progress>,
        context: RequestContext<RoleServer>,
    ) -> Answer {
        let (key, held) = state.borrow().held(resume.session)?;
        let action = resume.action;
        let limit = match action {
            Action::Pause => SETTLE,
            Action::Wait => Duration::from_secs(resume.wait_seconds.unwrap_or(60)),
            Action::Continue | Action::Next | Action::StepIn | Action::StepOut => Duration::from_secs(resume.wait_seconds.unwrap_or(30)),
        };
        let Some((after, temporary)) = held.session.resume(resume).await? else { return Ok(answered(&state, key, &held.session).await) };
        let phase = held.session.settle((action != Action::Wait).then_some(after), limit, reporter(&progress, &context, limit), &context.ct).await;
        if let Some(temporary) = temporary {
            held.session.forget(temporary).await?;
        }
        match (action, held.session.stops() > after, phase.ended()) {
            (Action::Pause, false, false) => Err(Reason::Unpaused.of(format_args!("pause, {} s", SETTLE.as_secs())).into()),
            (Action::Pause, true, false) if !held.session.in_program().await? => Err(Reason::AdapterFrame.of("pause").into()),
            (Action::Pause | Action::Wait | Action::Continue | Action::Next | Action::StepIn | Action::StepOut, _, _) => Ok(answered(&state, key, &held.session).await),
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
        Ok(cancelled.run_until_cancelled(held.session.evaluate(evaluate)).await.ok_or_else(|| Reason::Cancelled.of("call"))??.into_iter().collect())
    }

    async fn started(&self, state: &watch::Sender<Debugging>, started: Started, again: Option<(u32, Registry)>, progress: &Progress, context: &RequestContext<RoleServer>) -> Answer {
        let language = started.language.ok_or_else(|| Reason::Required.of(Argument::Language))?;
        let (named, argument) = match started.action {
            Lifecycle::Attach if language == Language::Extendscript => {
                let decoded = serde_path_to_error::deserialize::<_, Hosted>(Value::Object(started.settings.clone()));
                (decoded.map_err(|source| Reason::Unreadable.by("settings", source))?.specifier, Argument::Specifier)
            }
            Lifecycle::Attach => (started.pid.map(|pid| format!("pid {pid}")).or_else(|| started.address.map(|address| address.to_string())).or_else(|| started.websocket.clone()), Argument::Attached),
            Lifecycle::Launch | Lifecycle::List | Lifecycle::Restart | Lifecycle::Detach =>
                (started.program.as_ref().map(ToString::to_string).or_else(|| started.module.clone()).or_else(|| started.test.clone()).or_else(|| started.url.clone()), Argument::Launched),
        };
        let name = named.ok_or_else(|| Reason::Required.of(argument))?;
        let root = rasm_mcp::roots(context).await.into_iter().next().map(Utf8PathBuf::from_path_buf).transpose().map_err(|path| Reason::Unreadable.of(format_args!("{} as UTF-8", path.display())))?;
        let caller = root.unwrap_or_else(|| self.folder.clone());
        let (again, kept) = again.unzip();
        let registry = kept.map_or_else(|| Registry::of(language, started.breakpoints.clone(), started.functions.clone(), started.exceptions.clone()), Ok)?;
        let (session, limit) = match started.action {
            Lifecycle::Attach => {
                let process = started.pid.map(Target::read).transpose()?;
                let mut environment = Environment::of(started.cwd.clone().or_else(|| process.as_ref().and_then(|held| held.folder.clone())), &caller).await?;
                if let (Language::Dotnet, Some(process)) = (language, &process) {
                    environment.variables.insert("TMPDIR".into(), process.pipe()?.as_os_str().into());
                }
                let (adapter, configuration) = Adapter::attached(language, environment, &started, process.as_ref()).await?;
                (Session::open(adapter, Request::Attach { pid: started.pid }, configuration, registry, &self.tracker).await?, Duration::from_secs(started.wait_seconds.unwrap_or(0)))
            }
            Lifecycle::Launch | Lifecycle::List | Lifecycle::Restart | Lifecycle::Detach => {
                let test = started.test.as_ref().map(|test| started.cwd.as_deref().unwrap_or(&caller).join(test).into_string());
                let folder = started.cwd.clone().or_else(|| started.program.as_deref().filter(|_| test.is_none()).and_then(Utf8Path::parent).map(Utf8Path::to_owned));
                let launch = Started { test, ..started.clone() };
                let (adapter, configuration) = Adapter::launched(language, Environment::of(folder, &caller).await?, &launch, &registry.files()).await?;
                (Session::open(adapter, Request::Launch { test: launch.test.is_some() }, configuration, registry, &self.tracker).await?, Duration::from_secs(started.wait_seconds.unwrap_or(10)))
            }
        };
        let mut key = 0;
        state.send_modify(|debugging| {
            key = again.unwrap_or_else(|| debugging.opened.saturating_add(1));
            debugging.opened = debugging.opened.max(key);
            debugging.sessions.insert(key, Held { session: session.clone(), language, name, seen: Seen::default(), started });
            debugging.target = Some(key);
        });
        session.settle(None, limit, reporter(progress, context, limit), &context.ct).await;
        let tracer = session.state().tracer.map(|tracer| Row::new(["tracer"]).value(tracer));
        Ok(iter::once(Row::new(["session"]).value(key)).chain(tracer).chain(answered(state, key, &session).await.rows).collect())
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn call<const N: usize>(tool: fn() -> Tool, given: [(&str, Value); N]) -> Call { Call { tool: tool().name, given: given.into_iter().map(|(key, value)| (key.to_owned(), value)).collect() } }

pub(crate) fn session_call<const N: usize>(given: [(&str, Value); N]) -> Call { call(Derang::session_tool_attr, given) }

pub(crate) fn resume_call<const N: usize>(given: [(&str, Value); N]) -> Call { call(Derang::resume_tool_attr, given) }

pub(crate) fn read_call<const N: usize>(given: [(&str, Value); N]) -> Call { call(Derang::read_tool_attr, given) }

fn always_loaded() -> MetaObject { MetaObject(JsonObject::from_iter([("anthropic/alwaysLoad".to_owned(), Value::Bool(true))])) }

fn reporter<'call>(progress: &'call Progress, context: &'call RequestContext<RoleServer>, limit: Duration) -> impl Fn(Duration, Option<String>) + 'call {
    move |elapsed, message| {
        if let Some(token) = context.meta.get_progress_token() {
            progress.report(message.into_iter().fold(ProgressNotificationParam::new(token, elapsed.as_secs_f64()).with_total(limit.as_secs_f64()), ProgressNotificationParam::with_message));
        }
    }
}

async fn answered(state: &watch::Sender<Debugging>, key: u32, session: &Session) -> Report {
    let seen = state.borrow().sessions.get(&key).map_or_else(Seen::default, |held| held.seen.clone());
    let (rows, advanced) = session.snapshot(key, &seen).await;
    state.send_modify(|debugging| {
        debugging.sessions.entry(key).and_modify(|held| held.seen = advanced);
    });
    rows.into_iter().collect()
}
