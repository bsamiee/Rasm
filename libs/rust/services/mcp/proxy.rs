use core::sync::atomic::{AtomicU64, AtomicUsize, Ordering};
use core::time::Duration;
use core::{fmt, iter};
use std::collections::BTreeSet;
use std::error::Report;
use std::io;
use std::sync::Arc;

use backon::ExponentialBuilder;
use bytes::Bytes;
use futures::{StreamExt as _, TryFutureExt as _, stream};
use jiff::{SignedDuration, Timestamp};
use memchr::memmem::Finder;
use nonempty_collections::NEVec;
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use rmcp::ErrorData;
use rmcp::model::{ConstString as _, DiscoverRequestMethod, Implementation, InitializeRequestParams, InitializeResultMethod, ServerCapabilities, ServerJsonRpcMessage};
use serde::{Deserialize, Serialize};
use serde_json::value::RawValue;
use serde_with::DefaultOnError;
use tokio::io::{AsyncRead, AsyncWrite, AsyncWriteExt as _, BufWriter};
use tokio::sync::{mpsc, oneshot, watch};
use tokio_util::codec::FramedRead;
use tokio_util::sync::CancellationToken;

use self::actor::{Actor, Control, Event};
use self::jsonrpc::{Envelope, Line, Lines, Method, decode, encoded};
use self::routing::Calls;
use crate::shared::{list_changes, resynced};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Default, Serialize, Deserialize, derive_more::Display)]
#[display(rename_all = "lowercase")]
#[serde(rename_all = "lowercase")]
pub enum Phase {
    #[default]
    Starting,
    Up,
    Down,
    Idle,
    Stopped,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, derive_more::Display, derive_more::IsVariant)]
#[display(rename_all = "lowercase")]
#[serde(rename_all = "lowercase")]
pub enum Lifecycle {
    Initialize,
    Discover,
}

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
pub struct Liveness {
    pub quiet: Duration,
    pub grace: Duration,
}

#[derive(Debug, Clone, Copy)]
pub struct IdleTimeout {
    pub ratio: u32,
    pub floor: Duration,
    pub ceiling: Duration,
}

#[derive(Debug, Clone)]
pub struct Policy {
    pub client: InitializeRequestParams,
    pub restart: ExponentialBuilder,
    pub handshake: Duration,
    pub probation: Duration,
    pub liveness: Option<Liveness>,
    pub idle: IdleTimeout,
    pub line: usize,
    pub queue: usize,
}

#[derive(Debug)]
pub struct Link<R, W, C> {
    pub reader: R,
    pub writer: W,
    pub closed: C,
}

#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
pub struct Key {
    pub method: Method,
    pub target: Option<Box<str>>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Profile {
    pub lifecycle: Lifecycle,
    pub handshake: Box<RawValue>,
    pub cost: Duration,
    pub askers: BTreeSet<Key>,
    pub quiet: BTreeSet<Key>,
    #[serde(default)]
    pub responsive: BTreeSet<Key>,
}

#[serde_with::serde_as]
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct History {
    pub profile: Option<Profile>,
    pub failures: usize,
    #[serde_as(as = "DefaultOnError")]
    #[serde(default)]
    pub cause: Option<NEVec<Cause>>,
    pub until: Option<Timestamp>,
}

#[derive(Debug, Clone, Default, Serialize)]
pub struct Status {
    pub phase: Phase,
    pub sessions: usize,
    pub starts: u32,
    pub failures: usize,
    pub delay: Duration,
    pub cause: Option<NEVec<Cause>>,
    pub profile: Option<Arc<Profile>>,
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, thiserror::Error)]
#[error("{status}{}", fmt::from_fn(|formatter| match stderr {
    [] => Ok(()),
    [line] => write!(formatter, "\nstderr: {line}"),
    lines => {
        formatter.write_str("\nstderr:")?;
        lines.iter().try_for_each(|line| write!(formatter, "\n  {line}"))
    }
}))]
pub struct Exit {
    pub status: Box<str>,
    pub stderr: Vec<Box<str>>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, thiserror::Error)]
#[serde(tag = "_tag")]
pub enum Cause {
    #[error("handshake refused{}", fmt::from_fn(|formatter| [(DiscoverRequestMethod::VALUE, discover), (InitializeResultMethod::VALUE, initialize)]
        .iter()
        .try_for_each(|(method, answer)| match answer {
            Some(ErrorData { code, message, data: _ }) => write!(formatter, ", {method}: {} {message}", code.0),
            None => write!(formatter, ", {method}: no result"),
        })))]
    Refused { discover: Option<ErrorData>, initialize: Option<ErrorData> },
    #[error("unresponsive")]
    Unresponsive,
    #[error("{0}")]
    Exited(Exit),
}

// --- [SERVICES] ------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub struct Proxy {
    events: mpsc::Sender<Event>,
    controls: mpsc::Sender<Control>,
    stopping: CancellationToken,
    status: watch::Receiver<Status>,
    in_flight: Arc<AtomicUsize>,
    joined: Arc<AtomicU64>,
    client: Implementation,
    line: usize,
    queue: usize,
}

impl Proxy {
    pub fn new<F, A, R, W, C>(policy: Policy, history: History, connect: F) -> (Self, impl Future<Output = ()> + Send)
    where
        F: FnMut(CancellationToken) -> A + Send,
        A: Future<Output = Result<Link<R, W, C>, Exit>> + Send,
        R: AsyncRead + Send + Unpin,
        W: AsyncWrite + Send + Unpin,
        C: Future<Output = Exit> + Send,
    {
        let ((events, inbox), (controls, controlled), stopping) = (mpsc::channel(policy.queue), mpsc::channel(1), CancellationToken::new());
        let History { profile, failures, cause, until } = history;
        let delay = until.map(|until| until.duration_since(Timestamp::now())).filter(SignedDuration::is_positive).map_or(Duration::ZERO, SignedDuration::unsigned_abs);
        let phase = match (failures, delay.is_zero()) {
            (0, _) => Phase::Starting,
            (1.., true) => Phase::Idle,
            (1.., false) => Phase::Down,
        };
        let (status, watched) = watch::channel(Status { phase, failures, delay, cause, profile: profile.map(Arc::new), ..Status::default() });
        let in_flight = Arc::new(AtomicUsize::new(0));
        let proxy = Self {
            events,
            controls,
            stopping: stopping.clone(),
            status: watched,
            in_flight: Arc::clone(&in_flight),
            joined: Arc::new(AtomicU64::new(0)),
            client: policy.client.client_info.clone(),
            line: policy.line,
            queue: policy.queue,
        };
        (proxy, Actor::new(policy, connect, inbox, controlled, stopping, status, Calls::new(in_flight)).run())
    }

    #[must_use]
    pub fn status(&self) -> watch::Receiver<Status> { self.status.clone() }

    #[must_use]
    pub fn in_flight(&self) -> usize { self.in_flight.load(Ordering::Relaxed) }

    pub async fn serve<R, W>(&self, reader: R, writer: W) -> io::Result<()>
    where
        R: AsyncRead + Send + Unpin + 'static,
        W: AsyncWrite + Send + Unpin + 'static,
    {
        let stopped = |mpsc::error::SendError(_)| io::Error::from(io::ErrorKind::ConnectionAborted);
        let named = Finder::new(InitializeResultMethod::VALUE);
        let initializes = |line: &Line| match line {
            Line::Whole(line) if named.find(line).is_some() => match decode::<Envelope<'_>>(line) {
                Ok(envelope) => envelope.method == Some(Method::Initialize),
                Err(error) => {
                    tracing::trace!({ EXCEPTION_MESSAGE } = %Report::new(&error), "client line unreadable");
                    false
                }
            },
            Line::Whole(_) | Line::Oversized { head: _, tail: _ } => false,
        };
        let mut lines = FramedRead::new(reader, Lines::new(self.line));
        let (session, cut) = (self.joined.fetch_add(1, Ordering::Relaxed), CancellationToken::new());
        let (out, mut outbound) = mpsc::channel(self.queue);
        self.events.send(Event::Joined { session, out, cut: cut.clone() }).await.map_err(stopped)?;
        let (mut writer, mut batch) = (BufWriter::new(writer), Vec::new());
        loop {
            tokio::select! {
                biased;
                () = cut.cancelled() => break Ok(()),
                count = outbound.recv_many(&mut batch, self.queue) => {
                    if count == 0 {
                        break Ok(());
                    }
                    let writing = async {
                        for chunk in &batch {
                            writer.write_all(chunk).await?;
                        }
                        if outbound.is_empty() { writer.flush().await } else { Ok(()) }
                    };
                    tokio::select! {
                        biased;
                        () = cut.cancelled() => break Ok(()),
                        written = writing => if let Err(error) = written {
                            break Err(error);
                        },
                    }
                    batch.clear();
                }
                read = lines.next() => match read {
                    Some(Ok(first)) if initializes(&first) => {
                        let (asked, mut answered) = oneshot::channel();
                        self.events.send(Event::Lifecycle { session, asked }).await.map_err(stopped)?;
                        let mut early = Vec::new();
                        let lifecycle = loop {
                            tokio::select! {
                                biased;
                                lifecycle = &mut answered => break lifecycle.map_err(io::Error::other)?,
                                line = lines.next(), if early.len() < self.queue => match line.transpose()? {
                                    Some(line) => early.push(line),
                                    None => return Ok(()),
                                },
                            }
                        };
                        let leading = iter::once(first).chain(early);
                        if lifecycle == Some(Lifecycle::Discover) {
                            writer.flush().await?;
                            return Box::pin(forward::serve(self, session, stream::iter(leading.map(Ok)).chain(lines), writer.into_inner(), outbound, cut)).await;
                        }
                        for line in leading {
                            self.events.send(Event::Line { session, line }).await.map_err(stopped)?;
                        }
                    }
                    Some(Ok(line)) => if let Err(mpsc::error::SendError(_)) = self.events.send(Event::Line { session, line }).await {
                        break Ok(());
                    },
                    Some(Err(error)) => break Err(error),
                    None => break Ok(()),
                },
            }
        }
    }

    pub fn replace(&self) { let (Ok(()) | Err(mpsc::error::TrySendError::Full(_) | mpsc::error::TrySendError::Closed(_))) = self.controls.try_send(Control::Replace); }

    pub async fn drain(&self, settle: Duration) {
        let (drained, done) = oneshot::channel();
        let asked = self.controls.send(Control::Drain { settle, drained }).map_err(|mpsc::error::SendError(_)| io::ErrorKind::ConnectionAborted.into());
        if let Err(error) = asked.and_then(|()| done.map_err(io::Error::other)).await {
            tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(&error), "server stopped before its calls drained");
        }
    }

    pub async fn stop(&self) {
        self.stopping.cancel();
        self.events.closed().await;
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn announced(handshake: &[u8]) -> Vec<Bytes> {
    #[derive(Deserialize)]
    struct Declared {
        capabilities: ServerCapabilities,
    }
    let changes = decode::<Declared>(handshake).map(|Declared { capabilities }| resynced(&list_changes(&capabilities), []).map(|change| encoded(&ServerJsonRpcMessage::notification(change))));
    match changes.map_err(serde_path_to_error::Error::into_inner).and_then(Iterator::collect) {
        Ok(lines) => lines,
        Err(error) => {
            tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(&error), "server capabilities unreadable");
            Vec::new()
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod actor;
mod forward;
pub(crate) mod jsonrpc;
pub(crate) mod pool;
mod routing;
pub(crate) mod session;
mod upstream;
