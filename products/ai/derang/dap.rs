use core::fmt::Write as _;
use core::mem::DropGuard;
use core::str;
use std::collections::BTreeMap;
use std::error::Report;
use std::io;
use std::sync::Arc;
use std::sync::nonpoison::Mutex;

use bytes::{Buf as _, BytesMut};
use dap_types::messages::{self, Message, Response};
use dap_types::requests::{Cancel, Request};
use dap_types::{CancelArguments, Capabilities, ErrorResponse};
use futures::{StreamExt as _, TryFutureExt as _};
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use serde::de::DeserializeOwned;
use serde_json::{Map, Value};
use tokio::io::AsyncWrite;
use tokio::sync::{mpsc, oneshot};
use tokio_stream::wrappers::UnboundedReceiverStream;
use tokio_util::codec::{Decoder, Encoder, FramedWrite};
use tokio_util::sync::CancellationToken;
use tokio_util::task::TaskTracker;

use crate::{DerangError, Fault};

// --- [CONSTANTS] -----------------------------------------------------------------------

pub(crate) const LENGTH: &str = "Content-Length:";
const SEPARATOR: &str = "\r\n\r\n";

// --- [SERVICES] ------------------------------------------------------------------------

pub(crate) struct Framing;

impl Decoder for Framing {
    type Error = io::Error;
    type Item = Result<Message, serde_path_to_error::Error<serde_json::Error>>;

    fn decode(&mut self, src: &mut BytesMut) -> Result<Option<Self::Item>, io::Error> {
        let framed = memchr::memmem::find(src, SEPARATOR.as_bytes()).map(|end| {
            let header = str::from_utf8(&src[..end]).map_err(io::Error::other)?;
            let stated = header.lines().find_map(|line| line.strip_prefix(LENGTH)).ok_or_else(|| io::Error::new(io::ErrorKind::InvalidData, Fault::Frame { header: header.to_owned() }))?;
            let (start, length) = (end + SEPARATOR.len(), stated.trim().parse().map_err(io::Error::other)?);
            let total = start.checked_add(length).ok_or_else(|| io::Error::new(io::ErrorKind::InvalidData, Fault::Overflow { start, length }))?;
            let message = src.get(start..total).map(decoded::<Message>);
            Ok(message.inspect(|_| src.advance(total)))
        });
        framed.transpose().map(Option::flatten)
    }
}

impl Encoder<Message> for Framing {
    type Error = io::Error;

    fn encode(&mut self, item: Message, dst: &mut BytesMut) -> Result<(), io::Error> {
        let body = serde_json::to_vec(&item).map_err(io::Error::other)?;
        write!(dst, "{LENGTH} {}{SEPARATOR}", body.len()).map_err(io::Error::other)?;
        dst.extend_from_slice(&body);
        Ok(())
    }
}

#[derive(Debug)]
struct Link {
    outgoing: Result<mpsc::UnboundedSender<Message>, Option<Arc<io::Error>>>,
    sent: u64 = 0,
    cancels: bool = false,
    waiters: BTreeMap<u64, oneshot::Sender<Response>> = BTreeMap::new(),
}

impl Link {
    fn close(&mut self, cause: Option<Arc<io::Error>>) {
        self.outgoing = match (&self.outgoing, cause) {
            (Ok(_) | Err(None), cause @ Some(_)) | (Ok(_), cause @ None) => Err(cause),
            (Err(held), None | Some(_)) => Err(held.clone()),
        };
        self.waiters.clear();
    }

    fn send(&mut self, message: impl FnOnce(u64) -> Message) -> Result<u64, DerangError> {
        let outgoing = self.outgoing.as_ref().map_err(|source| DerangError::Died { suspension: None, source: source.clone() })?;
        self.sent = self.sent.strict_add(1);
        outgoing.send(message(self.sent)).map_err(|mpsc::error::SendError(_)| DerangError::Died { suspension: None, source: None })?;
        Ok(self.sent)
    }
}

#[derive(Debug, Clone)]
pub(crate) struct Connection {
    link: Arc<Mutex<Link>>,
    closed: CancellationToken,
}

impl Connection {
    pub(crate) fn open(writer: impl AsyncWrite + Send + 'static, tracker: &TaskTracker) -> Self {
        let (outgoing, queued) = mpsc::unbounded_channel();
        let written = UnboundedReceiverStream::new(queued).map(Ok).forward(FramedWrite::new(writer, Framing));
        let link = Arc::new(Mutex::new(Link { outgoing: Ok(outgoing), .. }));
        let closed = CancellationToken::new();
        let (weak, notified) = (Arc::downgrade(&link), closed.clone());
        tracker.spawn(written.unwrap_or_else(move |error| {
            tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(&error), "adapter message unwritten");
            let cause = Arc::new(error);
            weak.upgrade().into_iter().for_each(|active| active.with_mut(|held| held.close(Some(cause.clone()))));
            notified.cancel();
        }));
        Self { link, closed }
    }

    pub(crate) fn is_closed(&self) -> bool { self.link.lock().outgoing.as_ref().map_or(true, mpsc::UnboundedSender::is_closed) }

    pub(crate) fn close(&self, cause: Option<Arc<io::Error>>) {
        self.link.with_mut(|link| link.close(cause));
        self.closed.cancel();
    }

    pub(crate) async fn closed(&self) -> Option<Arc<io::Error>> {
        self.closed.cancelled().await;
        self.cause()
    }

    fn cause(&self) -> Option<Arc<io::Error>> { self.link.lock().outgoing.as_ref().err().cloned().flatten() }

    pub(crate) fn declare(&self, capabilities: &Capabilities) { self.link.with_mut(|link| link.cancels = capabilities.supports_cancel_request.unwrap_or_default()); }

    pub(crate) async fn request<R>(&self, arguments: R::Arguments) -> Result<R::Response, DerangError>
    where R: Request {
        let request = encode::<R>(arguments)?;
        let (waiter, answered) = oneshot::channel();
        let sent = self.link.with_mut(|link| link.send(request).inspect(|&seq| link.waiters.extend([(seq, waiter)])))?;
        let _abandoned = DropGuard::new(sent, |seq| {
            let cancelling = CancelArguments { request_id: Some(seq), progress_id: None };
            let cancelled =
                self.link.with_mut(|link| (link.waiters.remove(&seq).is_some() && link.cancels).then(|| encode::<Cancel>(cancelling)).transpose()?.map(|message| link.send(message)).transpose());
            cancelled.map_or_else(|error| tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(error), seq, "cancel unsent"), drop);
        });
        let closed = |oneshot::error::RecvError { .. }| DerangError::Died { suspension: None, source: self.cause() };
        let Response { success, body, message, .. } = answered.await.map_err(closed)?;
        let unreadable = |source| DerangError::from(Fault::Answer { command: R::COMMAND, source });
        match (success, body) {
            (true, Some(body)) => serde_path_to_error::deserialize(body).map_err(unreadable),
            (true, None) => serde_path_to_error::deserialize(Value::Null).or_else(|_null| serde_path_to_error::deserialize(Value::Object(Map::new()))).map_err(unreadable),
            (false, body) => {
                let refusal = body.map(serde_path_to_error::deserialize::<_, ErrorResponse>).transpose().map_err(unreadable)?.and_then(|refused| refused.error);
                let variables = refusal.as_ref().and_then(|held| held.variables.as_ref()).map(serde_path_to_error::deserialize::<_, BTreeMap<String, String>>).transpose().map_err(unreadable)?;
                let detail = refusal.map(|held| variables.iter().flatten().fold(held.format, |text, (name, value)| text.replace(&format!("{{{name}}}"), value)));
                Err(Fault::Refused { command: R::COMMAND, message, detail }.into())
            }
        }
    }

    pub(crate) fn answer(&self, response: Response) { _ = self.link.with_mut(|link| link.waiters.remove(&response.request_seq)).map(|waiter| drop(waiter.send(response))); }

    pub(crate) fn respond(&self, asked: &messages::Request, refusal: Option<String>) -> Result<(), DerangError> {
        let answer = |seq| Message::Response(Response { seq, request_seq: asked.seq, success: refusal.is_none(), command: asked.command.clone(), body: None, message: refusal });
        self.link.with_mut(|link| link.send(answer)).map(drop)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn encode<R>(arguments: R::Arguments) -> Result<impl FnOnce(u64) -> Message, io::Error>
where R: Request {
    let arguments = Some(serde_json::to_value(arguments)?);
    Ok(move |seq| Message::Request(messages::Request { seq, command: R::COMMAND.to_owned(), arguments }))
}

pub(crate) fn decoded<T>(input: &[u8]) -> Result<T, serde_path_to_error::Error<serde_json::Error>>
where T: DeserializeOwned {
    let (mut decoder, mut track) = (serde_json::Deserializer::from_slice(input), serde_path_to_error::Track::new());
    T::deserialize(serde_path_to_error::Deserializer::new(&mut decoder, &mut track))
        .and_then(|value| decoder.end().map(|()| value))
        .map_err(|error| serde_path_to_error::Error::new(track.path(), error))
}
