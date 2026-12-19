use core::time::Duration;
use core::{iter, mem};
use std::sync::Arc;

use camino::Utf8PathBuf;
use jiff::SignedDuration;
use rasm_mcp::Progress;
use rasm_mcp::errors::ToolError;
use rasm_mcp::handles::{Handle as _, Handles};
use rasm_mcp::report::{Report, Row};
use rasm_mcp::routing::{RouterError, Routers, Server};
use rmcp::handler::server::common::Extension;
use rmcp::handler::server::wrapper::Parameters;
use rmcp::{tool, tool_router};
use schemars::JsonSchema;
use serde::{Deserialize, Serialize};
use tokio_util::sync::CancellationToken;
use tokio_util::task::TaskTracker;

use crate::adapter::Language;
use crate::adapter::target::{AttachTarget, Launch, Start, Target};
use crate::errors::{DerangError, Fault};
use crate::session::breakpoints::{self, BreakpointTarget, Edit, Registry, Restart};
use crate::session::inspection::{self, Evaluate, Read, Subject};
use crate::session::shutdown::Ending;
use crate::session::stops::{self, Resume};
use crate::session::{Session, SessionId};
use crate::uxp::DeveloperTools;

const RETENTION: SignedDuration = SignedDuration::from_hours(4);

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
                let kept = session.read(|held| held.registry.restart());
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
        self.within(edit.session, None, true, async |session| breakpoints::edit(session, edit).await).await
    }

    #[tool(
        description = "Continue, step, run until or jump to a line, rerun a frame, or pause, then answer the next stop, the exit, or that the program runs; wait answers the stop held or the next",
        annotations(destructive_hint = false, open_world_hint = false)
    )]
    async fn resume(&self, Parameters(resume): Parameters<Resume>, Extension(progress): Extension<Progress>) -> Result<Report, ToolError<DerangError>> {
        self.within(resume.session, resume.program, true, async |session| stops::resume(session, resume, &progress).await).await
    }

    #[tool(
        description = "Read the stopped program: frames, scopes and their values, children of a value, threads, modules with symbol status, loaded sources and their text, the exception, or output",
        annotations(read_only_hint = true, idempotent_hint = true, open_world_hint = false)
    )]
    async fn read(&self, Parameters(read): Parameters<Read>) -> Result<Report, ToolError<DerangError>> {
        let include_notices = !matches!(read.of, Subject::Output { .. });
        self.within(read.session, read.program, include_notices, async |session| inspection::read(session, read).await).await
    }

    #[tool(description = "Evaluate an expression, run a debugger console command, or set a variable, and answer the result and what the program printed", annotations(open_world_hint = false))]
    async fn evaluate(&self, Parameters(evaluate): Parameters<Evaluate>, cancelled: CancellationToken) -> Result<Report, ToolError<DerangError>> {
        self.within(evaluate.session, evaluate.program, true, async |session| cancelled.run_until_cancelled(inspection::evaluate(session, evaluate)).await.unwrap_or(Err(Fault::Cancelled.into())))
            .await
    }

    async fn start<T>(&self, id: SessionId, asked: Start<T, Option<Language>>, kept: Option<Restart>, progress: &Progress, cancelled: &CancellationToken) -> Result<Report, ToolError<DerangError>>
    where Target: From<T> {
        let unwatched = asked.breakpoints.iter().find_map(|spec| match &spec.target {
            BreakpointTarget::Data { watch, .. } => Some(watch),
            BreakpointTarget::Number { .. } | BreakpointTarget::Statement { .. } | BreakpointTarget::Function { .. } => None,
        });
        unwatched.map_or(Ok(()), |watch| Err(DerangError::from(Fault::Unwatched { watch: watch.clone() })))?;
        let target = Target::from(asked.target);
        let derived = match asked.language {
            Some(language) => Some(language),
            None => target.language().await?,
        };
        let (language, target) = match derived {
            Some(language) => Ok((language, target)),
            None => Err(DerangError::from(Fault::Language { target: Box::new(target) })),
        }?;
        let mut start = Start { language, target, ..asked };
        let default = match start.target {
            Target::Launch(_) => 10,
            Target::Attach(_) => 0,
        };
        let waited = Duration::from_secs(start.wait_seconds.unwrap_or(default));
        let holder = self.sessions.list().into_iter().find_map(|(other, session)| (other != id && matches!(start.target, Target::Attach(_)) && session.start.target == start.target).then_some(other));
        let opening = async {
            let registry = match &kept {
                Some(before) => before.renew(start.language).await?,
                None => Registry::of(start.language, mem::take(&mut start.breakpoints), start.exceptions.take()).await?,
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
        let rebound = kept.map_or_default(|before| session.read(|held| before.changes(&held.registry)));
        self.sessions.hold(id, session);
        Ok(head.chain(rows).chain(rebound).collect())
    }

    async fn within(&self, id: SessionId, program: Option<usize>, include_notices: bool, call: impl AsyncFnOnce(&Session) -> Result<Vec<Row>, DerangError>) -> Result<Report, ToolError<DerangError>> {
        let session = self.sessions.get(id).map_err(DerangError::from)?;
        let rows = call(&session).await.map_err(|source| DerangError::Session { session: id, program, source: Box::new(source) })?;
        Ok(include_notices.then(|| stops::notices(&session)).into_iter().flatten().chain(rows).collect())
    }
}
