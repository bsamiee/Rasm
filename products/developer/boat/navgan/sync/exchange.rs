use core::future::ready;
use core::num::ParseIntError;
use core::pin::pin;
use core::time::Duration;
use std::error::Report;
use std::fs::File;
use std::{env, io};

use bytes::Bytes;
use futures::{FutureExt as _, StreamExt as _, TryStreamExt as _, future, stream};
use rasm_processes::{Group, drive, stdio};
use tokio::io::AsyncWriteExt as _;
use tokio::process::ChildStdin;
use tokio::select;
use tokio::sync::mpsc::{UnboundedReceiver, UnboundedSender, unbounded_channel};
use tokio::time::{Instant, interval};
use tokio_stream::wrappers::{IntervalStream, UnboundedReceiverStream};
use tokio_util::codec::FramedRead;
use tokio_util::io::ReaderStream;

use crate::errors::AppError;
use crate::runner::{EXIT_MISSING, Host, Piece, Trailer, TrailerFilter};
use crate::transport::TransferError;

const FRAME: usize = 64 * 1024;
const TICK: Duration = Duration::from_millis(100);
const EXIT_LIMIT: Duration = Duration::from_secs(5);
pub(super) const CANCEL_GRACE: Duration = Duration::from_secs(15);
const CLEANUP_LIMIT: Duration = Duration::from_secs(600);

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub(crate) struct Timing {
    pub blocked: Duration,
    pub apply: Duration,
    pub steps: Duration,
}

#[derive(Debug, Clone, PartialEq, strum::Display)]
#[strum(serialize_all = "kebab-case")]
pub(crate) enum Event {
    Synced,
    Launching(String),
    Timing {
        timing: Timing,
        cpu_model: Option<String>,
    },
    Step {
        name: String,
        seconds: f64,
        why: Option<String>,
    },
    Started,
    Ready,
    #[strum(to_string = "listening {0}")]
    Listening(u16),
    #[strum(to_string = "hand-back {0}")]
    HandBack(String),
    #[strum(to_string = "failed-step {0}")]
    FailedStep(String),
    NoDirectory,
    Reattached,
    #[strum(to_string = "{0}")]
    Other(String),
}

impl From<String> for Event {
    fn from(value: String) -> Self {
        match (value.as_str(), value.split_once(' ')) {
            ("synced", _) => Self::Synced,
            ("started", _) => Self::Started,
            ("ready", _) => Self::Ready,
            ("no-directory", _) => Self::NoDirectory,
            (_, Some(("hand-back", line))) => Self::HandBack(line.to_owned()),
            (_, Some(("failed-step", step))) => Self::FailedStep(step.to_owned()),
            (_, Some(("listening", port))) if let Ok(port) = port.parse() => Self::Listening(port),
            (_, Some(("step", fields)))
                if let Some((name, measured)) = fields.split_once(' ')
                    && let (seconds, why) = measured.split_once(' ').map_or((measured, None), |(seconds, why)| (seconds, Some(why)))
                    && let Ok(seconds) = seconds.parse() =>
                Self::Step { name: name.to_owned(), seconds, why: why.map(str::to_owned) },
            (_, Some(("timing", fields))) => {
                let mut fields = fields.splitn(4, ' ');
                let [blocked, apply, steps] = [(); 3].map(|()| match fields.next().map(|field| field.parse().map(Duration::try_from_secs_f64)) {
                    Some(Ok(Ok(elapsed))) => elapsed,
                    Some(Ok(Err(core::time::TryFromFloatSecsError { .. })) | Err(core::num::ParseFloatError { .. })) | None => Duration::ZERO,
                });
                Self::Timing { timing: Timing { blocked, apply, steps }, cpu_model: fields.next().map(str::to_owned) }
            }
            _ => Self::Other(value),
        }
    }
}

pub(crate) trait Sink {
    fn stdout(&mut self, bytes: &[u8]);
    fn stderr(&mut self, bytes: &[u8]);
    fn event(&mut self, _event: Event) {}
    fn note(&mut self, _message: core::fmt::Arguments<'_>) {}
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum CancelState {
    None,
    Soft,
    Hard,
}

pub(crate) trait CancelProbe {
    fn failure(&self) -> Option<AppError> { None }
    fn state(&self) -> CancelState;
}

#[derive(Debug)]
pub(crate) struct NeverCancel;

impl CancelProbe for NeverCancel {
    fn state(&self) -> CancelState { CancelState::None }
}

pub(super) async fn cancelled(cancel: &dyn CancelProbe) { _ = IntervalStream::new(interval(TICK)).filter(|_| ready(cancel.state() != CancelState::None)).next().await; }

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum Stdin {
    Closed,
    Held,
    Forwarded,
}

#[derive(Debug, Default)]
pub(super) struct Job {
    pub armed: bool,
    pub attached: bool,
    pub boot: Option<String>,
    pub stdout: u64,
    pub stderr: u64,
}

pub(super) struct Spec<'nonce> {
    pub args: Vec<String>,
    pub nonce: &'nonce str,
    pub header: Vec<u8>,
    pub pack: Option<File>,
    pub sync_limit: Option<Duration>,
    pub stdin: Stdin,
    pub orphan_grace: Duration,
}

#[derive(Debug)]
pub(super) struct Exchange {
    pub status: Option<i32>,
    pub trailer: Option<Trailer>,
    pub cancelled: bool,
    pub beside: bool,
}

impl Exchange {
    pub(super) fn runner_missing(&self) -> bool { self.trailer.is_none() && self.status == Some(EXIT_MISSING) }
}

pub(super) fn run(host: &Host, spec: Spec<'_>, job: Option<&mut Job>, sink: &mut dyn Sink, cancel: &dyn CancelProbe) -> Result<Exchange, AppError> {
    let (control, controls) = unbounded_channel();
    let mut watch = Watch {
        control: (spec.stdin != Stdin::Closed).then_some(control),
        sync: spec.sync_limit.map(|limit| (Instant::now(), limit)),
        cleanup: match env::var_os("BOATPARTY_TEST_CLEANUP_SECONDS").as_deref().and_then(std::ffi::OsStr::to_str).map(str::parse) {
            Some(Ok(seconds)) => Duration::from_secs(seconds).min(CLEANUP_LIMIT),
            Some(Err(ParseIntError { .. })) | None => CLEANUP_LIMIT,
        },
        job,
        sink,
        cancel,
        ..
    };
    let ended = drive(async {
        let (group, stdin, stdout, stderr) = Group::piped(host.command(&spec.args).into(), spec.orphan_grace)?;
        let fed = feed(stdin, spec.header, spec.pack, spec.stdin, controls);
        let output = stream::select(ReaderStream::with_capacity(stdout, FRAME).map_ok(Piece::Stdout), FramedRead::with_capacity(stderr, TrailerFilter::new(spec.nonce), FRAME));
        Ok(group.reap_after(Duration::from_millis(1500), watch.read(output, fed)).await)
    })
    .flatten()
    .map_err(TransferError::io("starting the runner"))?;

    let status = match ended {
        Ok((status, limit)) => status.code().filter(|_| limit != Some(Duration::ZERO)),
        Err(error) => {
            watch.disconnected(TransferError::io("waiting for the runner")(error));
            None
        }
    };
    watch.failure.map(|failure| host.explain_timeout(failure.into())).or_else(|| cancel.failure()).map_or(Ok(()), Err)?;
    Ok(Exchange { status, trailer: watch.trailer, cancelled: watch.cancelled.is_some(), beside: watch.beside })
}

async fn feed(mut stdin: ChildStdin, header: Vec<u8>, pack: Option<File>, mode: Stdin, mut controls: UnboundedReceiver<&'static [u8]>) -> io::Result<()> {
    stdin.write_all(&header).await?;
    drop(header);
    future::OptionFuture::from(pack.map(async |file| tokio::io::copy(&mut tokio::fs::File::from_std(file), &mut stdin).await)).await.transpose()?;
    stdin.flush().await?;
    match mode {
        Stdin::Held => UnboundedReceiverStream::new(controls)
            .map(Ok)
            .try_fold(stdin, async |mut pipe, bytes| {
                pipe.write_all(bytes).await?;
                pipe.flush().await.map(|()| pipe)
            })
            .await
            .map(drop),
        Stdin::Forwarded if controls.recv().await.is_some() => {
            let input = ReaderStream::with_capacity(stdio::stdin()?, FRAME).chain(stream::once(ready(Ok(Bytes::new()))));
            let forwarded = input.try_fold(stdin, async |mut pipe, piece| {
                pipe.write_all(format!("{}\n", piece.len()).as_bytes()).await?;
                pipe.write_all(&piece).await?;
                pipe.flush().await.map(|()| pipe)
            });
            select! {
                sent = forwarded => {
                    let _open = sent?;
                    _ = controls.recv().await;
                    Ok(())
                },
                _ = controls.recv() => Ok(()),
            }
        }
        Stdin::Closed | Stdin::Forwarded => Ok(()),
    }
}

struct Watch<'run> {
    trailer: Option<Trailer> = None,
    control: Option<UnboundedSender<&'static [u8]>>,
    sync: Option<(Instant, Duration)>,
    cleanup: Duration,
    exited: Option<(u8, Instant)> = None,
    trailed: Option<Instant> = None,
    cancelled: Option<Instant> = None,
    failure: Option<TransferError> = None,
    beside: bool = false,
    job: Option<&'run mut Job>,
    sink: &'run mut dyn Sink,
    cancel: &'run dyn CancelProbe,
}

impl Watch<'_> {
    async fn read(&mut self, output: impl stream::Stream<Item = io::Result<Piece>>, fed: impl Future<Output = io::Result<()>>) -> Duration {
        let state = (self, pin!(output), pin!(fed.fuse()), interval(TICK), interval(Duration::from_millis(500)));
        let ticks = stream::unfold(state, async |(watch, mut chunks, mut sending, mut tick, mut renewal)| {
            let received = select! {
                chunk = chunks.next() => match chunk {
                    Some(Ok(piece)) => {
                        watch.receive(piece);
                        Some(Ok(()))
                    }
                    Some(Err(error)) => Some(Err(error)),
                    None => None,
                },
                sent = &mut sending => Some(match sent {
                    Err(error) if error.kind() == io::ErrorKind::BrokenPipe => Ok(()),
                    outcome => outcome,
                }),
                _ = renewal.tick(), if watch.cancelled.is_none() && watch.job.as_ref().is_some_and(|job| job.armed) => {
                    watch.control(b"H");
                    Some(Ok(()))
                },
                _ = tick.tick() => Some(Ok(())),
            };
            let end = match received {
                None => Some(EXIT_LIMIT),
                Some(Ok(())) => watch.overdue().then_some(Duration::ZERO),
                Some(Err(error)) => {
                    watch.disconnected(TransferError::io("streaming the runner's input and output")(error));
                    Some(Duration::ZERO)
                }
            };
            Some((end, (watch, chunks, sending, tick, renewal)))
        });
        pin!(ticks.filter_map(ready)).next().await.unwrap_or(EXIT_LIMIT)
    }

    fn disconnected(&mut self, error: TransferError) {
        match self.job {
            Some(Job { armed: true, .. }) => self.sink.note(format_args!("{}", Report::new(error))),
            _ => _ = self.failure.get_or_insert(error),
        }
    }

    fn control(&self, bytes: &'static [u8]) {
        self.control.iter().for_each(|control| control.send(bytes).unwrap_or_else(|source| tracing::debug!(error = %Report::new(source), "runner input closed")));
    }

    fn receive(&mut self, piece: Piece) {
        let attached = self.job.as_mut().filter(|job| job.attached);
        match piece {
            Piece::Stdout(bytes) => {
                self.job.iter_mut().for_each(|job| job.stdout += bytes.len() as u64);
                self.sink.stdout(&bytes);
            }
            Piece::Stderr(bytes) => {
                attached.into_iter().for_each(|job| job.stderr += bytes.len() as u64);
                self.sink.stderr(&bytes);
            }
            Piece::Event { text, bytes } => {
                attached.into_iter().for_each(|job| job.stderr += bytes as u64);
                self.event(text);
            }
            Piece::Partial(bytes) => {
                attached.is_none().then(|| self.sink.stderr(&bytes));
            }
            Piece::Trailer(trailer) => {
                self.exited = None;
                self.trailed = Some(Instant::now());
                self.trailer = trailer;
            }
        }
    }

    fn event(&mut self, text: String) {
        match (text.as_str(), &mut self.job) {
            (line, _)
                if let Some(code) = line.strip_prefix("exited ")
                    && let Ok(code) = code.parse() =>
                _ = self.exited.get_or_insert((code, Instant::now())),
            ("beside", _) => self.beside = true,
            (line, Some(job)) if let Some(boot) = line.strip_prefix("boot ") => job.boot = Some(boot.to_owned()),
            ("attached", Some(job)) => job.attached = true,
            ("armed", Some(job)) => {
                job.armed = true;
                self.sync = None;
                self.sink.event(Event::Synced);
            }
            ("synced" | "started", _) => {
                self.sync = None;
                (text == "started").then(|| self.control(b""));
                self.sink.event(text.into());
            }
            _ => self.sink.event(text.into()),
        }
    }

    fn cancel(&mut self, at: Instant) {
        self.cancelled = Some(at);
        match self.job {
            Some(_) => self.control(b"C\n"),
            None => self.control = None,
        }
    }

    fn overdue(&mut self) -> bool {
        let now = Instant::now();
        let past = |at: Option<Instant>, limit| at.is_some_and(|at| now.duration_since(at) > limit);
        let state = self.cancel.state();
        (state == CancelState::Soft && self.cancelled.is_none()).then(|| self.cancel(now));
        match self.sync {
            _ if state == CancelState::Hard => {
                self.cancelled.get_or_insert(now);
                true
            }
            Some((began, limit)) if now.duration_since(began) > limit => {
                self.failure = Some(TransferError::StepTimeout { step: "sync before command start".to_owned(), limit });
                true
            }
            _ => {
                self.exited.filter(|&(_, at)| self.cancelled.is_none() && now.duration_since(at) >= self.cleanup).into_iter().for_each(|(code, _)| {
                    self.failure = Some(TransferError::Cleanup { code, limit: self.cleanup });
                    self.cancel(now);
                });
                past(self.trailed, EXIT_LIMIT) || past(self.cancelled, CANCEL_GRACE)
            }
        }
    }
}
