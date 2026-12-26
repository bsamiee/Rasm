use core::pin::pin;
use core::time::Duration;
use std::fs::File;
use std::process::Stdio;
use std::{env, io};

use bytes::Bytes;
use futures::future::Either;
use futures::{FutureExt as _, StreamExt as _, TryStreamExt as _, future, stream};
use rasm_processes::{Group, drive};
use tokio::io::AsyncWriteExt as _;
use tokio::process::{ChildStdin, Command};
use tokio::select;
use tokio::sync::mpsc::{UnboundedReceiver, UnboundedSender, unbounded_channel};
use tokio::sync::oneshot;
use tokio::time::{Instant, interval, sleep};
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
    fn from(text: String) -> Self {
        match text.split_once(' ').unwrap_or((&text, "")) {
            ("synced", "") => Self::Synced,
            ("started", "") => Self::Started,
            ("ready", "") => Self::Ready,
            ("no-directory", "") => Self::NoDirectory,
            ("hand-back", line) => Self::HandBack(line.to_owned()),
            ("failed-step", step) => Self::FailedStep(step.to_owned()),
            ("listening", port) if let Ok(port) = port.parse() => Self::Listening(port),
            ("step", fields)
                if let Some((name, measured)) = fields.split_once(' ')
                    && let (seconds, why) = measured.split_once(' ').map_or((measured, None), |(seconds, why)| (seconds, Some(why)))
                    && let Ok(seconds) = seconds.parse() =>
                Self::Step { name: name.to_owned(), seconds, why: why.map(str::to_owned) },
            ("timing", fields) => {
                let mut fields = fields.splitn(4, ' ');
                let [blocked, apply, steps] = [(); 3].map(|()| fields.next().and_then(|field| Duration::try_from_secs_f64(field.parse().ok()?).ok()).unwrap_or_default());
                Self::Timing { timing: Timing { blocked, apply, steps }, cpu_model: fields.next().map(str::to_owned) }
            }
            _ => Self::Other(text),
        }
    }
}

pub(crate) trait Sink {
    fn stdout(&mut self, bytes: &[u8]);
    fn stderr(&mut self, bytes: &[u8]);
    fn event(&mut self, _event: Event) {}
    fn note(&mut self, _message: &str) {}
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

pub(super) async fn cancelled(cancel: &dyn CancelProbe) {
    stream::unfold((), async |()| {
        (cancel.state() == CancelState::None).then_some(())?;
        sleep(TICK).await;
        Some(((), ()))
    })
    .for_each(async |()| ())
    .await;
}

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
    pub header: String,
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
    let mut command = Command::from(host.command(&spec.args));
    command.stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::piped());
    let (control, controls) = unbounded_channel();
    let mut watch = Watch {
        filter: TrailerFilter::new(spec.nonce),
        control: (spec.stdin != Stdin::Closed).then_some(control),
        sync: spec.sync_limit.map(|limit| (Instant::now(), limit)),
        cleanup: env::var("BOATPARTY_TEST_CLEANUP_SECONDS").ok().and_then(|seconds| seconds.parse().ok()).map_or(CLEANUP_LIMIT, Duration::from_secs).min(CLEANUP_LIMIT),
        job,
        sink,
        cancel,
        ..
    };
    let ended = drive(async {
        let mut group = Group::spawn(command, spec.orphan_grace)?;
        let pipes = group.stdin().take().zip(group.stdout().take()).zip(group.stderr().take());
        let ((stdin, stdout), stderr) = pipes.ok_or(io::ErrorKind::BrokenPipe)?;
        let fed = feed(stdin, spec.header, spec.pack, spec.stdin == Stdin::Forwarded, controls);
        let output = stream::select(ReaderStream::with_capacity(stdout, FRAME).map_ok(Either::Left), ReaderStream::with_capacity(stderr, FRAME).map_ok(Either::Right));
        let (stop, stopped) = oneshot::channel();
        let reading = async {
            let limit = watch.read(output, fed).await;
            _ = stop.send(limit);
            limit
        };
        Ok(group.reap(Duration::from_millis(1500), async { stopped.await.unwrap_or_default() }, reading).await)
    })
    .flatten()
    .map_err(TransferError::io("starting the runner"))?;

    match &mut watch.job {
        Some(streamed) if streamed.attached => streamed.stderr += watch.filter.consumed(),
        _ => watch.sink.stderr(&watch.filter.end()),
    }
    watch.failure.map(|failure| host.explain_timeout(failure.into())).or_else(|| cancel.failure()).map_or(Ok(()), Err)?;
    Ok(Exchange {
        status: ended.ok().filter(|(_, limit)| *limit != Some(Duration::ZERO)).and_then(|(status, _)| status.code()),
        trailer: watch.filter.result(),
        cancelled: watch.cancelled.is_some(),
        beside: watch.beside,
    })
}

async fn feed(mut stdin: ChildStdin, header: String, pack: Option<File>, forwards: bool, mut controls: UnboundedReceiver<&'static [u8]>) -> io::Result<()> {
    stdin.write_all(header.as_bytes()).await?;
    future::OptionFuture::from(pack.map(async |file| tokio::io::copy(&mut tokio::fs::File::from_std(file), &mut stdin).await)).await.transpose()?;
    stdin.flush().await?;
    let available = match forwards {
        true if controls.recv().await.is_some() => {
            let forwarded = ReaderStream::with_capacity(tokio::io::stdin(), FRAME).chain(stream::once(future::ready(Ok(Bytes::new())))).try_fold(stdin, async |mut stdin, piece| {
                stdin.write_all(format!("{}\n", piece.len()).as_bytes()).await?;
                stdin.write_all(&piece).await?;
                stdin.flush().await.map(|()| stdin)
            });
            select! {
                sent = forwarded => sent.map(Some),
                None = controls.recv() => Ok(None),
            }
        }
        _ => Ok(Some(stdin)),
    }?;
    future::OptionFuture::from(available.map(|stdin| {
        stream::unfold(controls, async |mut controls| controls.recv().await.map(|bytes| (Ok(bytes), controls))).try_fold(stdin, async |mut stdin, bytes| {
            stdin.write_all(bytes).await?;
            stdin.flush().await.map(|()| stdin)
        })
    }))
    .await
    .transpose()
    .map(drop)
}

struct Watch<'run> {
    filter: TrailerFilter,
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
    async fn read(&mut self, output: impl stream::Stream<Item = io::Result<Either<Bytes, Bytes>>>, fed: impl Future<Output = io::Result<()>>) -> Duration {
        let (output, fed) = (pin!(output), pin!(fed.fuse()));
        let ticks = stream::unfold((self, output, fed, interval(TICK), interval(Duration::from_millis(500))), async |(watch, mut output, mut fed, mut tick, mut renewal)| {
            let ended = select! {
                chunk = output.next() => match chunk {
                    None => true,
                    Some(Ok(Either::Left(bytes))) => {
                        watch.stdout(&bytes);
                        false
                    }
                    Some(Ok(Either::Right(bytes))) => {
                        watch.stderr(bytes);
                        false
                    }
                    Some(Err(_)) => false,
                },
                _ = &mut fed => false,
                _ = renewal.tick(), if watch.cancelled.is_none() && watch.job.as_ref().is_some_and(|job| job.armed) => {
                    watch.control(b"H");
                    false
                }
                _ = tick.tick() => false
            };
            let limit = ended.then_some(EXIT_LIMIT).or_else(|| watch.overdue().then_some(Duration::ZERO));
            Some((limit, (watch, output, fed, tick, renewal)))
        });
        pin!(ticks.filter_map(future::ready)).next().await.unwrap_or(EXIT_LIMIT)
    }

    fn control(&self, bytes: &'static [u8]) { _ = self.control.as_ref().map(|control| control.send(bytes)); }

    fn stdout(&mut self, bytes: &[u8]) {
        self.job.iter_mut().for_each(|job| job.stdout += bytes.len() as u64);
        self.sink.stdout(bytes);
    }

    fn stderr(&mut self, bytes: Bytes) {
        self.filter.push(bytes);
        self.follow_stderr();
    }

    fn follow_stderr(&mut self) {
        match self.filter.next() {
            Some(piece) => {
                match piece {
                    Piece::Bytes(printed) => self.sink.stderr(&printed),
                    Piece::Event(text) => self.event(text),
                }
                become self.follow_stderr()
            }
            None => {
                self.filter.complete().then(|| {
                    self.exited = None;
                    self.trailed.get_or_insert_with(Instant::now);
                });
            }
        }
    }

    fn event(&mut self, text: String) {
        match (text.split_once(' ').unwrap_or((&text, "")), &mut self.job) {
            (("exited", code), _) if let Ok(code) = code.parse() => _ = self.exited.get_or_insert((code, Instant::now())),
            (("beside", _), _) => self.beside = true,
            (("boot", boot), Some(job)) => job.boot = Some(boot.to_owned()),
            (("attached", _), Some(job)) => job.attached = true,
            (("armed", _), Some(job)) => {
                job.armed = true;
                self.sync = None;
                self.sink.event(Event::Synced);
            }
            (("synced" | "started", _), _) => {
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
        match (self.cancel.state(), self.cancelled) {
            (CancelState::Hard, held) => {
                self.cancelled = held.or(Some(now));
                true
            }
            cancellation => {
                (cancellation == (CancelState::Soft, None)).then(|| self.cancel(now));
                match self.sync.filter(|(began, limit)| now.duration_since(*began) > *limit) {
                    Some((_, limit)) => {
                        self.failure = Some(TransferError::StepTimeout { step: "sync before command start".to_owned(), limit });
                        true
                    }
                    None => {
                        self.exited.filter(|(_, at)| self.cancelled.is_none() && now.duration_since(*at) >= self.cleanup).into_iter().for_each(|(code, _)| {
                            self.failure = Some(TransferError::Cleanup { code, limit: self.cleanup });
                            self.cancel(now);
                        });
                        past(self.trailed, EXIT_LIMIT) || past(self.cancelled, CANCEL_GRACE)
                    }
                }
            }
        }
    }
}
