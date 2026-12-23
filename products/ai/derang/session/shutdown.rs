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
use crate::adapter::target::Target;
use crate::errors::DerangError;
#[cfg(unix)]
use crate::errors::Fault;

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

#[derive(Debug, Clone, derive_more::Display)]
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
pub(super) struct Released {
    outcome: DetachOutcome,
    observed: Option<ProcessObservation>,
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
        let (phase, debuggees) = session.state.send_modify(|held| {
            let phase = held.phase.clone();
            (!phase.ended()).then(|| held.phase = Phase::Detached);
            held.containers.clear();
            (phase, held.debuggees.clone())
        });
        let live = !phase.ended();
        let pid = session.attached.map(|held| held.pid).or_else(|| debuggees.get(session.first_program()).and_then(|debuggee| debuggee.pid));

        let released = stream::iter(debuggees.iter().enumerate().rev().filter(|(_, debuggee)| !debuggee.ended && !debuggee.connection.is_closed()));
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
        let wait = async |target_pid| match session.attached {
            Some(original) if original.refresh().await?.is_none() => Ok(()),
            _ => rasm_cli::process::exited(target_pid).await.map_err(DerangError::from),
        };
        let exited = attempt("program exit", pid.filter(|_| ends).and_then(NonZero::new).map(wait)).await;
        let suspension = match &phase {
            Phase::Failed(failed) if let DerangError::Died { suspension: Some(suspension), .. } = failed.as_ref() => Some(*suspension),
            Phase::Failed(_) => session.start.language.profile().refused,
            Phase::Starting | Phase::Running | Phase::Stopped(_) | Phase::Exited | Phase::Detached => None,
        };

        let (outcome, observed) = match (pid, exited, ended) {
            (None, _, true) | (Some(_), Some(()), _) => (DetachOutcome::Ended, None),
            (None, _, false) => (DetachOutcome::Unwatched, None),
            (Some(pid), None, _) => {
                let resume = cfg!(unix) && !ends;
                let current = observe_released(session.attached, pid, resume).await;
                match current {
                    Err(error) => (DetachOutcome::Unread(Arc::new(error)), None),
                    Ok(None) => (DetachOutcome::Ended, None),
                    Ok(Some((held, resume_fault))) => {
                        let outcome = resume_fault.map(DetachOutcome::Unread).or_else(|| suspension.map(DetachOutcome::Suspension)).unwrap_or(DetachOutcome::Live(held.liveness));
                        (outcome, Some(held))
                    }
                }
            }
        };
        Self { outcome, observed }
    }

    pub(super) async fn outcome(&self, refresh: bool) -> DetachOutcome {
        match OptionFuture::from(self.observed.filter(|_| refresh).map(ProcessObservation::refresh)).await {
            Some(Ok(None)) => DetachOutcome::Ended,
            Some(Err(error)) => DetachOutcome::Unread(Arc::new(error)),
            Some(Ok(Some(held))) if matches!(self.outcome, DetachOutcome::Live(_)) => DetachOutcome::Live(held.liveness),
            Some(Ok(Some(_))) | None => self.outcome.clone(),
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

async fn observe_released(original: Option<ProcessObservation>, pid: u32, resume: bool) -> Result<Option<(ProcessObservation, Option<Arc<DerangError>>)>, DerangError> {
    let observed = match original {
        Some(held) => held.refresh().await?,
        None => ProcessObservation::observe(pid).await?,
    };
    match observed.filter(|held| resume && held.liveness == Liveness::Stopped) {
        #[cfg(unix)]
        Some(held) => match held.continued().await {
            Err(error) if matches!(&error, DerangError::Fault(Fault::Signal { .. })) => Ok(Some((held, Some(Arc::new(error))))),
            Ok(resumed) => Ok(resumed.map(|current| (current, None))),
            Err(error) => Err(error),
        },
        _ => Ok(observed.map(|current| (current, None))),
    }
}
