use core::mem;
use core::time::Duration;

use backon::{BackoffBuilder as _, ExponentialBackoff, ExponentialBuilder};
use rasm_processes::drive;
use tokio::time::{Instant, timeout};

use super::arguments;
use super::exchange::{self, CancelProbe, CancelState, Event, Exchange, Job, Sink, Spec, Stdin};
use super::mirror::Reconnect;
use crate::errors::AppError;
use crate::runner::Host;
use crate::transport::{TransferError, output};

// --- [VALUES] --------------------------------------------------------------------------

const NOT_LAUNCHED: i32 = 97;
const RECORD_LOST: i32 = 98;

// --- [TYPES] ---------------------------------------------------------------------------

struct Follow<'run> {
    host: &'run Host,
    nonce: &'run str,
    project: &'run str,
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
        match last {
            last if !self.job.armed || !incomplete(&last) => {
                self.attempted.then(|| self.sink.event(Event::Reattached));
                Ok(Exchange { beside: self.beside, ..last })
            }
            last => become self.resume(last),
        }
    }

    fn resume(&mut self, last: Exchange) -> Result<Exchange, AppError> {
        self.cancel.failure().map_or(Ok(()), Err)?;
        match (self.cancel.state(), last.cancelled, last.status) {
            (CancelState::Soft | CancelState::Hard, ..) | (_, true, _) => {
                let args = arguments("cancel-run", self.project, [("nonce", Some(self.nonce.to_owned()))]);
                drop(output(self.host.command(&args), &[], "cancelling the run", Duration::from_secs(30)));
                Ok(Exchange { cancelled: true, ..last })
            }
            (_, _, Some(0 | RECORD_LOST)) => Err(TransferError::CommandLost.into()),
            _ if Instant::now() >= self.deadline => Err(TransferError::CommandLost.into()),
            _ => {
                (!mem::replace(&mut self.attempted, true)).then(|| self.sink.note("SSH disconnected; reconnecting to the running command"));
                let reply = (self.reconnect.repair)()?.then(|| self.attach()).transpose()?;
                match reply {
                    Some(reply @ Exchange { status: Some(NOT_LAUNCHED), .. }) => Ok(Exchange { status: Some(255), ..reply }),
                    reply => {
                        let last = match reply {
                            Some(reply) => Exchange { trailer: last.trailer.or(reply.trailer), ..reply },
                            None => last,
                        };
                        incomplete(&last).then(|| self.pause());
                        become self.finish(last)
                    }
                }
            }
        }
    }

    fn pause(&mut self) {
        let delay = self.pauses.next().unwrap_or_default();
        drop(drive(async { timeout(delay, exchange::cancelled(self.cancel)).await }));
    }

    fn attach(&mut self) -> Result<Exchange, AppError> {
        let named = [("nonce", Some(self.nonce.to_owned())), ("out", Some(self.job.stdout.to_string())), ("err", Some(self.job.stderr.to_string())), ("boot", self.job.boot.clone())];
        let again =
            Spec { args: arguments("reattach", self.project, named), nonce: self.nonce, header: String::new(), pack: None, sync_limit: None, stdin: Stdin::Held, orphan_grace: exchange::CANCEL_GRACE };
        self.job.attached = false;
        let exchange = exchange::run(self.host, again, Some(&mut self.job), self.sink, self.cancel)?;
        exchange.runner_missing().then(|| self.host.install()).transpose()?;
        self.job.attached.then(|| (self.pauses, self.deadline) = (pauses(), Instant::now() + self.reconnect.window));
        Ok(exchange)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn run(host: &Host, spec: Spec<'_>, project: &str, sink: &mut dyn Sink, cancel: &dyn CancelProbe, reconnect: Reconnect<'_>) -> Result<Exchange, AppError> {
    let nonce = spec.nonce;
    let mut job = Job::default();
    sink.event(Event::Launching(nonce.to_owned()));
    let exchange = exchange::run(host, spec, Some(&mut job), sink, cancel)?;
    Follow { host, nonce, project, sink, cancel, reconnect, job, beside: exchange.beside, pauses: pauses(), deadline: Instant::now() + reconnect.window, attempted: false }.finish(exchange)
}

fn incomplete(exchange: &Exchange) -> bool { exchange.trailer.is_none() || (exchange.status != Some(0) && !exchange.cancelled) }

fn pauses() -> ExponentialBackoff { ExponentialBuilder::default().with_min_delay(Duration::from_millis(200)).with_max_delay(Duration::from_secs(5)).without_max_times().build() }
