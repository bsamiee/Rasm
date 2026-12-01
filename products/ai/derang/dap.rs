use core::future::ready;
use core::mem::{self, DropGuard};
use core::{fmt, iter, str};
use std::collections::BTreeMap;
use std::error::Report;
use std::io;
use std::sync::Arc;
use std::sync::nonpoison::Mutex;

use bytes::{Buf as _, BytesMut};
use dap_types::messages::{Events, Message, Request as Asked, Response};
use dap_types::requests::{Cancel, Request};
use dap_types::{CancelArguments, Capabilities, ErrorResponse};
use futures::{StreamExt as _, TryFutureExt as _, TryStreamExt as _, stream};
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use serde_json::{Map, Value};
use tokio::io::{AsyncRead, AsyncWrite};
use tokio::sync::{mpsc, oneshot};
use tokio_util::codec::{Decoder, Encoder, FramedRead, FramedWrite};
use tokio_util::task::TaskTracker;

// --- [TYPES] ---------------------------------------------------------------------------

type Undecoded = serde_path_to_error::Error<serde_json::Error>;

pub(crate) type Listening = Box<dyn FnOnce(Box<dyn FnMut(Received) + Send>) + Send>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const LENGTH: &str = "Content-Length:";
const SEPARATOR: &str = "\r\n\r\n";

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug)]
pub(crate) enum Received {
    Event(Box<Events>),
    Asked(Asked),
    Closed(Option<Arc<io::Error>>),
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
pub(crate) enum DapError {
    #[error("adapter refused: {command}{}", fmt::from_fn(|formatter| iter::chain(message, error).try_for_each(|text| write!(formatter, ", {text}"))))]
    Refused { command: &'static str, message: Option<String>, error: Option<String> },
    #[error("adapter closed")]
    Closed { source: Option<Arc<io::Error>> },
    #[error("adapter answer undecodable: {command}")]
    Body { command: &'static str, source: Undecoded },
    #[error("request unencodable: {command}")]
    Encode { command: &'static str, source: serde_json::Error },
}

// --- [SERVICES] ------------------------------------------------------------------------

struct Framing;

impl Decoder for Framing {
    type Error = io::Error;
    type Item = Result<Message, Undecoded>;

    fn decode(&mut self, src: &mut BytesMut) -> Result<Option<Self::Item>, io::Error> {
        let Some(end) = memchr::memmem::find(src, SEPARATOR.as_bytes()) else { return Ok(None) };
        let header = str::from_utf8(&src[..end]).map_err(io::Error::other)?;
        let stated = header.lines().find_map(|line| line.strip_prefix(LENGTH)).ok_or_else(|| io::Error::new(io::ErrorKind::InvalidData, format!("frame header: {header}")))?;
        let length = stated.trim().parse::<usize>().map_err(io::Error::other)?;
        let start = end.saturating_add(SEPARATOR.len());
        let total = start.saturating_add(length);
        if src.len() < total {
            src.reserve(total.saturating_sub(src.len()));
            return Ok(None);
        }
        src.advance(start);
        Ok(Some(serde_path_to_error::deserialize(&mut serde_json::Deserializer::from_slice(&src.split_to(length)))))
    }
}

impl Encoder<Message> for Framing {
    type Error = io::Error;

    fn encode(&mut self, item: Message, dst: &mut BytesMut) -> Result<(), io::Error> {
        let body = serde_json::to_vec(&item).map_err(io::Error::other)?;
        dst.extend_from_slice(format!("{LENGTH} {}{SEPARATOR}", body.len()).as_bytes());
        dst.extend_from_slice(&body);
        Ok(())
    }
}

#[derive(Debug)]
struct Link {
    outgoing: Result<mpsc::UnboundedSender<Message>, Option<Arc<io::Error>>>,
    sent: u64,
    cancels: bool,
    waiters: BTreeMap<u64, oneshot::Sender<Result<Response, DapError>>>,
}

impl Link {
    fn send(&mut self, message: impl FnOnce(u64) -> Message) -> Result<(), DapError> {
        let outgoing = self.outgoing.as_ref().map_err(|cause| DapError::Closed { source: cause.clone() })?;
        self.sent = self.sent.saturating_add(1);
        outgoing.send(message(self.sent)).map_err(|mpsc::error::SendError(_)| DapError::Closed { source: None })
    }

    fn close(&mut self, cause: Option<&Arc<io::Error>>) {
        self.outgoing = Err(cause.cloned());
        for waiter in mem::take(&mut self.waiters).into_values() {
            drop(waiter.send(Err(DapError::Closed { source: cause.cloned() })));
        }
    }

    fn answer(&mut self, response: Response) {
        if let Some(waiter) = self.waiters.remove(&response.request_seq) {
            drop(waiter.send(Ok(response)));
        }
    }

    fn ask<R>(&mut self, arguments: R::Arguments) -> Result<u64, DapError>
    where R: Request {
        let encoded = serde_json::to_value(arguments).map_err(|source| DapError::Encode { command: R::COMMAND, source })?;
        self.send(|seq| Message::Request(Asked { seq, command: R::COMMAND.to_owned(), arguments: Some(encoded) }))?;
        Ok(self.sent)
    }
}

#[derive(Debug, Clone)]
pub(crate) struct Connection(Arc<Mutex<Link>>);

impl Connection {
    pub(crate) fn open<R, W>(reader: R, writer: W, tracker: &TaskTracker) -> (Self, Listening)
    where
        R: AsyncRead + Send + Unpin + 'static,
        W: AsyncWrite + Send + Unpin + 'static,
    {
        async fn read(reader: impl AsyncRead + Unpin, link: Arc<Mutex<Link>>, mut received: Box<dyn FnMut(Received) + Send>) {
            let read = FramedRead::new(reader, Framing).try_for_each(|frame| {
                match frame {
                    Ok(Message::Response(response)) => link.with_mut(|held| held.answer(response)),
                    Ok(Message::Event(event)) => received(Received::Event(event)),
                    Ok(Message::Request(asked)) => received(Received::Asked(asked)),
                    Err(undecoded) => tracing::warn!({ EXCEPTION_MESSAGE } = %Report::new(undecoded), "adapter message undecodable"),
                }
                ready(Ok(()))
            });
            let cause = read.await.err().map(Arc::new);
            link.with_mut(|held| held.close(cause.as_ref()));
            received(Received::Closed(cause));
        }
        let (outgoing, mut queued) = mpsc::unbounded_channel();
        let link = Arc::new(Mutex::new(Link { outgoing: Ok(outgoing), sent: 0, cancels: false, waiters: BTreeMap::new() }));
        let written = stream::poll_fn(move |context| queued.poll_recv(context)).map(Ok).forward(FramedWrite::new(writer, Framing));
        tracker.spawn(written.unwrap_or_else(|error| tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(error), "adapter message unwritten")));
        let (shared, owner) = (Arc::clone(&link), tracker.clone());
        (Self(link), Box::new(move |received| drop(owner.spawn(read(reader, shared, received)))))
    }

    pub(crate) fn declare(&self, capabilities: &Capabilities) { self.0.with_mut(|link| link.cancels = capabilities.supports_cancel_request.unwrap_or_default()); }

    pub(crate) fn request<R>(&self, arguments: R::Arguments) -> impl Future<Output = Result<R::Response, DapError>> + Send
    where R: Request {
        let (waiter, answered) = oneshot::channel();
        let sent = self.0.with_mut(|link| link.ask::<R>(arguments).inspect(|&seq| link.waiters.extend([(seq, waiter)])));
        let abandoned = sent.map(|seq| DropGuard::new(seq, move |seq| self.abandon(seq)));
        async move {
            let abandoned = abandoned?;
            let Response { success, body, message, .. } = answered.await.map_err(|oneshot::error::RecvError { .. }| DapError::Closed { source: None })??;
            DropGuard::dismiss(abandoned);
            let undecodable = |source| DapError::Body { command: R::COMMAND, source };
            match (success, body) {
                (true, Some(body)) => serde_path_to_error::deserialize(body).map_err(undecodable),
                (true, None) => serde_path_to_error::deserialize(Value::Null).or_else(|_null: Undecoded| serde_path_to_error::deserialize(Value::Object(Map::new()))).map_err(undecodable),
                (false, body) => {
                    let refusal = body.map(serde_path_to_error::deserialize::<_, ErrorResponse>).transpose().map_err(undecodable)?.and_then(|refused| refused.error);
                    let variables = refusal.as_ref().and_then(|held| held.variables.as_ref()).map(serde_path_to_error::deserialize::<_, BTreeMap<String, String>>).transpose().map_err(undecodable)?;
                    let error = refusal.map(|held| variables.iter().flatten().fold(held.format, |text, (name, value)| text.replace(&format!("{{{name}}}"), value)));
                    Err(DapError::Refused { command: R::COMMAND, message, error })
                }
            }
        }
    }

    pub(crate) fn respond(&self, asked: &Asked, refusal: Option<String>) -> Result<(), DapError> {
        self.0.with_mut(|link| link.send(|seq| Message::Response(Response { seq, request_seq: asked.seq, success: refusal.is_none(), command: asked.command.clone(), body: None, message: refusal })))
    }

    fn abandon(&self, seq: u64) {
        let cancelled = self.0.with_mut(|link| (link.waiters.remove(&seq).is_some() && link.cancels).then(|| link.ask::<Cancel>(CancelArguments { request_id: Some(seq), progress_id: None })));
        if let Some(Err(error)) = cancelled {
            tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(error), seq, "cancel unsent");
        }
    }
}
