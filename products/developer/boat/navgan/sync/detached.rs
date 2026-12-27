use core::time::Duration;
use std::error::Report;

use backon::{BackoffBuilder as _, ExponentialBackoff, ExponentialBuilder};
use rasm_processes::drive;
use tokio::time::{Instant, sleep};

use super::arguments;
use super::exchange::{self, CancelProbe, CancelState, Event, Exchange, Job, Sink, Spec, Stdin};
use super::mirror::Reconnect;
use crate::errors::AppError;
use crate::runner::Host;
use crate::transport::{TransferError, output};

// --- [TYPES] ---------------------------------------------------------------------------

struct Follow<'run> {
    host: &'run Host<'run>,
    nonce: &'run str,
    sink: &'run mut dyn Sink,
    cancel: &'run dyn CancelProbe,
    reconnect: Reconnect<'run>,
    job: Job,
    beside: bool,
    pauses: ExponentialBackoff,
    deadline: Instant,
    attempted: bool,
}

impl Follow<'_> {
    fn finish(&mut self, last: Exchange) -> Result<Exchange, AppError> {
        const RECORD_LOST: i32 = 98;
        self.cancel.failure().map_or(Ok(()), Err)?;
        match last.status {
            _ if !self.job.armed || !incomplete(&last) => {
                self.attempted.then(|| self.sink.event(Event::Reattached));
                Ok(Exchange { beside: self.beside, ..last })
            }
            _ if last.cancelled || self.cancel.state() != CancelState::None => {
                let args = arguments("cancel-run", [("nonce", Some(self.nonce.to_owned()))]);
                let step = "cancelling the run";
                output(self.host.command(&args, None), &[], step, Duration::from_secs(30))
                    .and_then(|ran| ran.status.success().ok_or_else(|| TransferError::Ssh { step: step.to_owned(), status: ran.status, stderr: crate::transport::text(&ran.stderr) }))
                    .unwrap_or_else(|error| self.sink.note(format_args!("{}", Report::new(error))));
                Ok(Exchange { cancelled: true, ..last })
            }
            Some(0 | RECORD_LOST) => Err(TransferError::CommandLost.into()),
            _ if Instant::now() >= self.deadline => Err(TransferError::CommandLost.into()),
            _ => become self.resume(last),
        }
    }

    fn resume(&mut self, last: Exchange) -> Result<Exchange, AppError> {
        const NOT_LAUNCHED: i32 = 97;
        (!core::mem::replace(&mut self.attempted, true)).then(|| self.sink.note(format_args!("SSH disconnected; reconnecting to the running command")));
        let next = match (self.reconnect.repair)()?.then(|| self.attach()).transpose()? {
            Some(reply) => Exchange { trailer: last.trailer.or(reply.trailer), ..reply },
            None => last,
        };
        match next.status {
            Some(NOT_LAUNCHED) => Ok(Exchange { status: Some(255), ..next }),
            _ => {
                incomplete(&next).then(|| self.pause()).transpose()?;
                become self.finish(next)
            }
        }
    }

    fn pause(&mut self) -> Result<(), TransferError> {
        let delay = self.pauses.next().unwrap_or_default();
        drive(async {
            tokio::select! { () = sleep(delay) => (), () = exchange::cancelled(self.cancel) => () }
        })
        .map_err(TransferError::io("waiting to reconnect"))
    }

    fn attach(&mut self) -> Result<Exchange, AppError> {
        let named = [("nonce", Some(self.nonce.to_owned())), ("out", Some(self.job.stdout.to_string())), ("err", Some(self.job.stderr.to_string())), ("boot", self.job.boot.clone())];
        let again = Spec {
            command: self.host.command(&arguments("reattach", named), None),
            nonce: self.nonce,
            header: Vec::new(),
            pack: None,
            sync_limit: None,
            stdin: Stdin::Held,
            orphan_grace: exchange::CANCEL_GRACE,
        };
        self.job.attached = false;
        let exchange = exchange::run(self.host, again, Some(&mut self.job), self.sink, self.cancel)?;
        exchange.runner_missing().then(|| self.host.install()).transpose()?;
        self.job.attached.then(|| (self.pauses, self.deadline) = (pauses(), Instant::now() + self.reconnect.window));
        Ok(exchange)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn run(host: &Host<'_>, spec: Spec<'_>, sink: &mut dyn Sink, cancel: &dyn CancelProbe, reconnect: Reconnect<'_>) -> Result<Exchange, AppError> {
    let nonce = spec.nonce;
    let mut job = Job::default();
    sink.event(Event::Launching(nonce.to_owned()));
    let exchange = exchange::run(host, spec, Some(&mut job), sink, cancel)?;
    Follow { host, nonce, sink, cancel, reconnect, job, beside: exchange.beside, pauses: pauses(), deadline: Instant::now() + reconnect.window, attempted: false }.finish(exchange)
}

fn incomplete(exchange: &Exchange) -> bool { exchange.trailer.is_none() || (exchange.status != Some(0) && !exchange.cancelled) }

fn pauses() -> ExponentialBackoff { ExponentialBuilder::default().with_min_delay(Duration::from_millis(200)).with_max_delay(Duration::from_secs(5)).without_max_times().build() }
