use core::future::ready;
use core::mem::{self, DropGuard};
use core::str;
use std::collections::BTreeMap;
use std::error::Report;
use std::io;
use std::sync::Arc;
use std::sync::nonpoison::Mutex;

use bytes::{Buf as _, BytesMut};
use dap_types::messages::{Events, Message, Request as Asked, Response};
use dap_types::requests::{Cancel, Request};
use dap_types::{CancelArguments, Capabilities, ErrorResponse};
use futures::stream::BoxStream;
use futures::{StreamExt as _, TryFutureExt as _, stream};
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use serde_json::{Map, Value};
use tokio::io::{AsyncRead, AsyncWrite};
use tokio::sync::{mpsc, oneshot};
use tokio_stream::wrappers::UnboundedReceiverStream;
use tokio_util::codec::{Decoder, Encoder, FramedRead, FramedWrite};
use tokio_util::task::TaskTracker;

use crate::{DerangError, Fault};

// --- [TYPES] ---------------------------------------------------------------------------

type Undecoded = serde_path_to_error::Error<serde_json::Error>;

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
    waiters: BTreeMap<u64, oneshot::Sender<Result<Response, DerangError>>>,
}

impl Link {
    fn send(&mut self, message: impl FnOnce(u64) -> Message) -> Result<(), DerangError> {
        let outgoing = self.outgoing.as_ref().map_err(|cause| DerangError::Died { stranded: None, source: cause.clone() })?;
        self.sent = self.sent.saturating_add(1);
        outgoing.send(message(self.sent)).map_err(|mpsc::error::SendError(_)| DerangError::Died { stranded: None, source: None })
    }

    fn close(&mut self, cause: Option<&Arc<io::Error>>) {
        self.outgoing = Err(cause.cloned());
        for waiter in mem::take(&mut self.waiters).into_values() {
            drop(waiter.send(Err(DerangError::Died { stranded: None, source: cause.cloned() })));
        }
    }

    fn answer(&mut self, response: Response) {
        if let Some(waiter) = self.waiters.remove(&response.request_seq) {
            drop(waiter.send(Ok(response)));
        }
    }

    fn ask<R>(&mut self, arguments: R::Arguments) -> Result<u64, DerangError>
    where R: Request {
        let encoded = serde_json::to_value(arguments).map_err(|source| Fault::Request { command: R::COMMAND, source })?;
        self.send(|seq| Message::Request(Asked { seq, command: R::COMMAND.to_owned(), arguments: Some(encoded) }))?;
        Ok(self.sent)
    }
}

#[derive(Debug, Clone)]
pub(crate) struct Connection(Arc<Mutex<Link>>);

impl Connection {
    pub(crate) fn open<R, W>(reader: R, writer: W, tracker: &TaskTracker) -> (Self, BoxStream<'static, Received>)
    where
        R: AsyncRead + Send + Unpin + 'static,
        W: AsyncWrite + Send + Unpin + 'static,
    {
        let (outgoing, queued) = mpsc::unbounded_channel();
        let link = Arc::new(Mutex::new(Link { outgoing: Ok(outgoing), sent: 0, cancels: false, waiters: BTreeMap::new() }));
        let written = UnboundedReceiverStream::new(queued).map(Ok).forward(FramedWrite::new(writer, Framing));
        tracker.spawn(written.unwrap_or_else(|error| tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(error), "adapter message unwritten")));
        let answering = Arc::clone(&link);
        let incoming = FramedRead::new(reader, Framing).filter_map(move |frame| {
            ready(match frame {
                Ok(Ok(Message::Response(response))) => {
                    answering.with_mut(|held| held.answer(response));
                    None
                }
                Ok(Ok(Message::Event(event))) => Some(Ok(Received::Event(event))),
                Ok(Ok(Message::Request(asked))) => Some(Ok(Received::Asked(asked))),
                Ok(Err(undecoded)) => {
                    tracing::warn!({ EXCEPTION_MESSAGE } = %Report::new(undecoded), "adapter message undecodable");
                    None
                }
                Err(error) => Some(Err(Arc::new(error))),
            })
        });
        let received = stream::unfold(Some((incoming, Arc::clone(&link))), async |reading| {
            let (mut frames, closing) = reading?;
            match frames.next().await {
                Some(Ok(received)) => Some((received, Some((frames, closing)))),
                ended @ (Some(Err(_)) | None) => {
                    let cause = ended.and_then(Result::err);
                    closing.with_mut(|held| held.close(cause.as_ref()));
                    Some((Received::Closed(cause), None))
                }
            }
        });
        (Self(link), received.boxed())
    }

    pub(crate) fn is_closed(&self) -> bool { self.0.lock().outgoing.as_ref().map_or(true, mpsc::UnboundedSender::is_closed) }

    pub(crate) fn declare(&self, capabilities: &Capabilities) { self.0.with_mut(|link| link.cancels = capabilities.supports_cancel_request.unwrap_or_default()); }

    pub(crate) fn request<R>(&self, arguments: R::Arguments) -> impl Future<Output = Result<R::Response, DerangError>> + Send
    where R: Request {
        let (waiter, answered) = oneshot::channel();
        let sent = self.0.with_mut(|link| link.ask::<R>(arguments).inspect(|&seq| link.waiters.extend([(seq, waiter)])));
        let abandoned = sent.map(|seq| DropGuard::new(seq, move |seq| self.abandon(seq)));
        async move {
            let abandoned = abandoned?;
            let Response { success, body, message, .. } = answered.await.map_err(|oneshot::error::RecvError { .. }| DerangError::Died { stranded: None, source: None })??;
            DropGuard::dismiss(abandoned);
            let unreadable = |source| DerangError::from(Fault::Answer { command: R::COMMAND, source });
            match (success, body) {
                (true, Some(body)) => serde_path_to_error::deserialize(body).map_err(unreadable),
                (true, None) => serde_path_to_error::deserialize(Value::Null).or_else(|_null: Undecoded| serde_path_to_error::deserialize(Value::Object(Map::new()))).map_err(unreadable),
                (false, body) => {
                    let refusal = body.map(serde_path_to_error::deserialize::<_, ErrorResponse>).transpose().map_err(unreadable)?.and_then(|refused| refused.error);
                    let variables = refusal.as_ref().and_then(|held| held.variables.as_ref()).map(serde_path_to_error::deserialize::<_, BTreeMap<String, String>>).transpose().map_err(unreadable)?;
                    let detail = refusal.map(|held| variables.iter().flatten().fold(held.format, |text, (name, value)| text.replace(&format!("{{{name}}}"), value)));
                    Err(Fault::Refused { command: R::COMMAND, message, detail }.into())
                }
            }
        }
    }

    pub(crate) fn respond(&self, asked: &Asked, refusal: Option<String>) -> Result<(), DerangError> {
        self.0.with_mut(|link| link.send(|seq| Message::Response(Response { seq, request_seq: asked.seq, success: refusal.is_none(), command: asked.command.clone(), body: None, message: refusal })))
    }

    fn abandon(&self, seq: u64) {
        let cancelled = self.0.with_mut(|link| (link.waiters.remove(&seq).is_some() && link.cancels).then(|| link.ask::<Cancel>(CancelArguments { request_id: Some(seq), progress_id: None })));
        if let Some(Err(error)) = cancelled {
            tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(error), seq, "cancel unsent");
        }
    }
}
