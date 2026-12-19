use core::cell::Cell;
use core::error::Error;
use core::num::NonZero;
use std::error::Report;
use std::sync::Arc;

use dap_types::{ContinueArguments, EvaluateArguments, EvaluateArgumentsContext, TerminateArguments, requests};
use futures::future::OptionFuture;
use futures::{StreamExt as _, stream};
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use schemars::JsonSchema;
use serde::{Deserialize, Serialize};
use tokio::time;

use super::breakpoints::{self, BindingUpdate};
use super::{Core, Debuggee, GRACE, Phase, Suspension};
use crate::adapter::attach::{Liveness, ProcessObservation};
use crate::adapter::target::{AttachTarget, Target};
use crate::errors::DerangError;

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "lowercase")]
pub(crate) enum Ending {
    #[default]
    #[schemars(description = "Leave an attached program running")]
    Detach,
    #[schemars(description = "End an attached program in place of leaving it running")]
    Terminate,
}

#[derive(Debug, derive_more::Display)]
pub(crate) enum DetachOutcome {
    #[display("ended")]
    Ended,
    Live(Liveness),
    #[display("left running")]
    Unwatched,
    Suspension(Suspension),
    #[display("unread, {}", Report::new(_0))]
    Unread(Arc<DerangError>),
}

#[derive(Debug)]
pub(super) enum Released {
    Ended,
    Unwatched,
    Unread(Arc<DerangError>),
    Process { observed: ProcessObservation, suspension: Option<Suspension>, resume_fault: Option<Arc<DerangError>> },
}

impl Released {
    pub(super) async fn end(session: &Core, ending: Ending) -> Self {
        async fn attempt<T, E>(step: &'static str, work: Option<impl Future<Output = Result<T, E>>>) -> Option<T>
        where E: Error {
            let ended = time::timeout(GRACE, work?).await.inspect_err(|_elapsed| tracing::debug!(step, "teardown step timed out")).ok()?;
            ended.inspect_err(|error| tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(error), step, "teardown step failed")).ok()
        }
        let ends = match ending {
            Ending::Terminate => true,
            Ending::Detach => matches!(session.start.target, Target::Launch(_)),
        };
        let snapshot = Cell::new((Phase::Detached, Vec::new()));
        session.state.send_modify(|held| {
            let phase = held.phase.clone();
            (!phase.ended()).then(|| held.phase = Phase::Detached);
            held.containers.clear();
            snapshot.set((phase, held.debuggees.clone()));
        });
        let (phase, debuggees) = snapshot.into_inner();
        let live = !phase.ended();
        session.closing.cancel();
        let pid = match &session.start.target {
            Target::Attach(AttachTarget::Pid(pid)) => Some(*pid),
            Target::Launch(_)
            | Target::Attach(AttachTarget::Address(_) | AttachTarget::Websocket(_) | AttachTarget::Uxp(_) | AttachTarget::Specifier(_) | AttachTarget::Wait(_) | AttachTarget::Core { .. }) =>
                debuggees.get(session.first_program()).and_then(|debuggee| debuggee.pid),
        };
        let released = stream::iter(debuggees.iter().enumerate().rev().filter(|(_, debuggee)| !debuggee.connection.is_closed()));
        released
            .for_each(async |(index, debuggee)| {
                let Debuggee { connection, capabilities, threads, .. } = debuggee.as_ref();
                let stopped = phase.focus(Some(index)).and_then(|stop| stop.thread(threads)).filter(|_| live && !ends);
                let closed = session.adapter.release.filter(|_| live && !ends && index == session.first_program());
                attempt("clear breakpoints", live.then(|| breakpoints::apply(session, index, BindingUpdate::Clear))).await;
                attempt("continue", stopped.map(|thread_id| connection.request::<requests::Continue>(ContinueArguments { thread_id, single_thread: None }))).await;
                let context = Some(EvaluateArgumentsContext::Repl);
                let evaluate = closed.map(|expression| EvaluateArguments { expression: expression.to_owned(), frame_id: None, line: None, column: None, source: None, context, format: None });
                attempt("release", evaluate.map(|arguments| connection.request::<requests::Evaluate>(arguments))).await;
                let terminates = live && ends && capabilities.supports_terminate_request == Some(true);
                attempt("terminate", terminates.then(|| connection.request::<requests::Terminate>(TerminateArguments { restart: None }))).await;
                attempt("disconnect", Some(connection.disconnect(Some(ends), Some(false)))).await;
                connection.close(None);
            })
            .await;
        session.quit.cancel();
        session.spawned.close();
        session.spawned.wait().await;
        let ended = ends || matches!(phase, Phase::Exited);
        let exited = OptionFuture::from(pid.map(|pid| attempt("program exit", NonZero::new(pid).filter(|_| ends).map(rasm_cli::process::exited)))).await;
        let suspension = match &phase {
            Phase::Failed(failed) if let DerangError::Died { suspension: Some(suspension), .. } = failed.as_ref() => Some(*suspension),
            Phase::Failed(_) => session.start.language.profile().refused,
            Phase::Starting | Phase::Running | Phase::Stopped(_) | Phase::Exited | Phase::Detached => None,
        };
        match (pid, exited.flatten().map(drop), ended) {
            (None, _, true) | (Some(_), Some(()), _) => Self::Ended,
            (None, _, false) => Self::Unwatched,
            (Some(pid), None, _) => {
                let observed = ProcessObservation::observe(pid).await;
                let halted = observed.as_ref().ok().copied().flatten().filter(|held| !ends && held.liveness == Liveness::Stopped);
                let resumed = cfg_select! {
                    unix => OptionFuture::from(halted.map(ProcessObservation::continued)).await,
                    _ => halted.and(None),
                };
                match (observed, resumed) {
                    (Err(error), _) | (Ok(_), Some(Ok(Err(error)))) => Self::Unread(Arc::new(error)),
                    (Ok(None), _) | (Ok(_), Some(Ok(Ok(None)))) => Self::Ended,
                    (Ok(Some(observed)), None) | (Ok(_), Some(Ok(Ok(Some(observed))))) => Self::Process { observed, suspension, resume_fault: None },
                    (Ok(Some(observed)), Some(Err(fault))) => Self::Process { observed, suspension, resume_fault: Some(Arc::new(fault)) },
                }
            }
        }
    }
}
