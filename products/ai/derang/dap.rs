use core::fmt::Write as _;
use core::mem::DropGuard;
use core::str;
use std::collections::{BTreeMap, HashMap};
use std::error::Report;
use std::io;
use std::sync::Arc;
use std::sync::nonpoison::Mutex;

use bytes::{Buf as _, BytesMut};
use dap_types::events::{self, Event as _};
use dap_types::messages::{self, Events, Message, Response};
use dap_types::requests::{Cancel, Disconnect, Request};
use dap_types::{CancelArguments, Capabilities, DisconnectArguments, ErrorResponse};
use futures::StreamExt as _;
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use serde::de::value::{MapDeserializer, SeqDeserializer};
use serde::de::{DeserializeOwned, Deserializer, IntoDeserializer, Visitor};
use serde::{Deserialize, Serialize as _, forward_to_deserialize_any};
use serde_json::ser::{Formatter, Serializer};
use serde_json::{Number, Value};
use tokio::io::AsyncWrite;
use tokio::sync::{mpsc, oneshot};
use tokio_stream::wrappers::ReceiverStream;
use tokio_util::codec::{Decoder, Encoder, FramedWrite};
use tokio_util::sync::CancellationToken;
use tokio_util::task::TaskTracker;

use crate::errors::{DerangError, Fault};

// --- [VALUES] --------------------------------------------------------------------------

const LENGTH: &str = "Content-Length:";
const SEPARATOR: &str = "\r\n\r\n";

// --- [TYPES] ---------------------------------------------------------------------------

// --- [CODEC]

#[derive(Deserialize)]
struct Envelope {
    event: Option<String>,
    body: Option<Payload>,
}

#[derive(Deserialize)]
#[serde(untagged)]
enum Payload {
    Null,
    Bool(bool),
    Integer(i64),
    Number(Number),
    String(String),
    Items(Vec<Self>),
    Fields(BTreeMap<String, Self>),
}

impl IntoDeserializer<'_, serde_json::Error> for Payload {
    type Deserializer = Self;

    fn into_deserializer(self) -> Self { self }
}

impl<'de> Deserializer<'de> for Payload {
    type Error = serde_json::Error;

    fn deserialize_any<V>(self, visitor: V) -> Result<V::Value, serde_json::Error>
    where V: Visitor<'de> {
        match self {
            Self::Null => visitor.visit_unit(),
            Self::Bool(flag) => visitor.visit_bool(flag),
            Self::Integer(integer) => visitor.visit_i64(integer),
            Self::Number(number) => number.deserialize_any(visitor),
            Self::String(text) => visitor.visit_string(text),
            Self::Items(items) => visitor.visit_seq(SeqDeserializer::new(items.into_iter())),
            Self::Fields(fields) => visitor.visit_map(MapDeserializer::new(fields.into_iter())),
        }
    }

    fn deserialize_u64<V>(self, visitor: V) -> Result<V::Value, serde_json::Error>
    where V: Visitor<'de> {
        match self {
            Self::Integer(id) => visitor.visit_u64(id.cast_unsigned()),
            other @ (Self::Null | Self::Bool(_) | Self::Number(_) | Self::String(_) | Self::Items(_) | Self::Fields(_)) => other.deserialize_any(visitor),
        }
    }

    fn deserialize_option<V>(self, visitor: V) -> Result<V::Value, serde_json::Error>
    where V: Visitor<'de> {
        match self {
            Self::Null => visitor.visit_none(),
            other @ (Self::Bool(_) | Self::Integer(_) | Self::Number(_) | Self::String(_) | Self::Items(_) | Self::Fields(_)) => visitor.visit_some(other),
        }
    }

    fn deserialize_newtype_struct<V>(self, _name: &'static str, visitor: V) -> Result<V::Value, serde_json::Error>
    where V: Visitor<'de> {
        visitor.visit_newtype_struct(self)
    }

    fn deserialize_enum<V>(self, _name: &'static str, _variants: &'static [&'static str], visitor: V) -> Result<V::Value, serde_json::Error>
    where V: Visitor<'de> {
        match self {
            Self::String(variant) => visitor.visit_enum(variant.into_deserializer()),
            other @ (Self::Null | Self::Bool(_) | Self::Integer(_) | Self::Number(_) | Self::Items(_) | Self::Fields(_)) => other.deserialize_any(visitor),
        }
    }

    forward_to_deserialize_any! {
        bool i8 i16 i32 i64 i128 u8 u16 u32 u128 f32 f64 char str string bytes byte_buf unit unit_struct seq tuple tuple_struct map struct identifier ignored_any
    }
}

struct SignedIds;

impl Formatter for SignedIds {
    fn write_u64<W>(&mut self, writer: &mut W, value: u64) -> io::Result<()>
    where W: ?Sized + io::Write {
        self.write_i64(writer, value.cast_signed())
    }
}

#[derive(Default)]
pub(crate) struct Framing {
    scanned: usize,
    body: Option<usize>,
    encoded: Vec<u8>,
}

impl Decoder for Framing {
    type Error = io::Error;
    type Item = Result<Message, serde_path_to_error::Error<serde_json::Error>>;

    fn decode(&mut self, src: &mut BytesMut) -> Result<Option<Self::Item>, io::Error> {
        let size = match self.body {
            Some(size) => Some(size),
            None => match memchr::memmem::find(src.get(self.scanned..).unwrap_or_default(), SEPARATOR.as_bytes()) {
                None => {
                    self.scanned = src.len().saturating_sub(SEPARATOR.len() - 1);
                    None
                }
                Some(offset) => {
                    let end = self.scanned + offset;
                    let header = str::from_utf8(src.split_at(end).0).map_err(io::Error::other)?;
                    let stated = header
                        .lines()
                        .find_map(|line| line.strip_prefix(LENGTH))
                        .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidData, format!("adapter frame header states no {LENGTH} {header}")))?;
                    let size = stated.trim().parse().map_err(io::Error::other)?;
                    src.advance(end + SEPARATOR.len());
                    self.scanned = 0;
                    Some(size)
                }
            },
        };
        self.body = size;

        Ok(size.filter(|&size| size <= src.len()).map(|size| {
            self.body = None;
            let frame = src.split_to(size);
            match decoded::<Envelope>(&frame)? {
                Envelope { event: Some(event), body: Some(body) } if event == events::Breakpoint::EVENT =>
                    serde_path_to_error::deserialize(body).map(Events::Breakpoint).map(Box::new).map(Message::Event),
                _ => serde_path_to_error::deserialize(decoded::<Payload>(&frame)?),
            }
        }))
    }

    fn decode_eof(&mut self, buf: &mut BytesMut) -> Result<Option<Self::Item>, io::Error> {
        match self.decode(buf)? {
            None if self.body.is_some() || !buf.is_empty() => Err(io::ErrorKind::UnexpectedEof.into()),
            frame => Ok(frame),
        }
    }
}

impl Encoder<Message> for Framing {
    type Error = io::Error;

    fn encode(&mut self, item: Message, dst: &mut BytesMut) -> Result<(), io::Error> {
        self.encoded.clear();
        item.serialize(&mut Serializer::with_formatter(&mut self.encoded, SignedIds)).map_err(io::Error::other)?;
        write!(dst, "{LENGTH} {}{SEPARATOR}", self.encoded.len()).map_err(io::Error::other)?;
        dst.extend_from_slice(&self.encoded);
        Ok(())
    }
}

// --- [TRANSPORT]

#[derive(Debug)]
struct Requests {
    outgoing: Result<mpsc::Sender<Message>, Option<Arc<io::Error>>>,
    sent: u64 = 0,
    cancels: bool = false,
    waiters: HashMap<u64, oneshot::Sender<Response>>,
}

impl Requests {
    const fn sequence(&mut self) -> u64 {
        self.sent = self.sent.strict_add(1);
        self.sent
    }

    fn abandon(&mut self, seq: u64) {
        let pending = self.waiters.remove(&seq);
        let permit = self.outgoing.as_ref().ok().filter(|_| self.cancels && pending.is_some()).cloned().map(mpsc::Sender::try_reserve_owned);
        match permit {
            Some(Ok(permit)) => match serde_json::to_value(CancelArguments { request_id: Some(seq), progress_id: None }) {
                Ok(arguments) => drop(permit.send(Message::Request(messages::Request { seq: self.sequence(), command: Cancel::COMMAND.to_owned(), arguments: Some(arguments) }))),
                Err(error) => tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(error), seq, "cancel undecodable"),
            },
            Some(Err(error)) => tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(error), seq, "cancel unsent"),
            None => (),
        }
    }

    fn close(&mut self, cause: Option<Arc<io::Error>>) {
        self.outgoing = Err(self.outgoing.as_mut().err().and_then(Option::take).or(cause));
        self.waiters = HashMap::new();
    }
}

#[derive(Debug)]
struct Link {
    requests: Mutex<Requests>,
    closed: CancellationToken,
}

#[derive(Debug, Clone)]
pub(crate) struct Connection(Arc<Link>);

impl Connection {
    pub(crate) fn open(writer: impl AsyncWrite + Send + 'static, tracker: &TaskTracker) -> Self {
        let (outgoing, queued) = mpsc::channel(64);
        let written = ReceiverStream::new(queued).map(Ok).forward(FramedWrite::new(writer, Framing::default()));
        let connection = Self(Arc::new(Link { requests: Mutex::new(Requests { outgoing: Ok(outgoing), waiters: HashMap::new(), .. }), closed: CancellationToken::new() }));
        let (weak, closed) = (Arc::downgrade(&connection.0), connection.0.closed.clone());
        let unwritten = move |error: io::Error| {
            tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(&error), "adapter message unwritten");
            _ = weak.upgrade().map(|link| Self(link).close(Some(Arc::new(error))));
        };
        tracker.spawn(async move {
            closed.run_until_cancelled(written).await.and_then(Result::err).into_iter().for_each(unwritten);
        });
        connection
    }

    pub(crate) fn declare(&self, capabilities: &Capabilities) { self.0.requests.with_mut(|link| link.cancels = capabilities.supports_cancel_request.unwrap_or_default()); }

    pub(crate) async fn request<R>(&self, arguments: R::Arguments) -> Result<R::Response, DerangError>
    where R: Request {
        self.begin::<R>(arguments).await?.await
    }

    pub(crate) async fn begin<R>(&self, arguments: R::Arguments) -> Result<impl Future<Output = Result<R::Response, DerangError>>, DerangError>
    where R: Request {
        let pending = self.start_request(R::COMMAND, serde_json::to_value(arguments).map_err(io::Error::from)?).await?;
        Ok(async move {
            match pending.await? {
                Some(body) => serde_path_to_error::deserialize(body),
                None => serde_path_to_error::deserialize(Payload::Null).or_else(|_null| serde_path_to_error::deserialize(Payload::Fields(BTreeMap::new()))),
            }
            .map_err(|source| DerangError::from(Fault::Answer { command: R::COMMAND, source }))
        })
    }

    async fn start_request(&self, command: &'static str, arguments: Value) -> Result<impl Future<Output = Result<Option<Payload>, DerangError>>, DerangError> {
        let (waiter, answered) = oneshot::channel();
        let sent = self.send(Message::Request(messages::Request { seq: 0, command: command.to_owned(), arguments: Some(arguments) }), Some(waiter)).await?;
        let abandoned = DropGuard::new(sent, |seq| self.0.requests.with_mut(|link| link.abandon(seq)));
        let substitute = |format: String, variables: Option<BTreeMap<String, String>>| variables.iter().flatten().fold(format, |text, (name, value)| text.replace(&format!("{{{name}}}"), value));
        Ok(async move {
            let _abandoned = abandoned;
            let closed = |oneshot::error::RecvError { .. }| DerangError::Died { suspension: None, source: self.cause() };
            let Response { success, body, message, .. } = answered.await.map_err(closed)?;
            let unreadable = |source| DerangError::from(Fault::Answer { command, source });
            if success {
                body.map(serde_path_to_error::deserialize::<_, Payload>).transpose().map_err(unreadable)
            } else {
                let refusal = body.map(serde_path_to_error::deserialize::<_, ErrorResponse>).transpose().map_err(unreadable)?.and_then(|refused| refused.error);
                let variables = refusal.as_ref().and_then(|held| held.variables.as_ref()).map(serde_path_to_error::deserialize::<_, BTreeMap<String, String>>).transpose().map_err(unreadable)?;
                Err(Fault::Refused { command, message, detail: refusal.map(|held| substitute(held.format, variables)) }.into())
            }
        })
    }

    pub(crate) fn answer(&self, response: Response) { _ = self.0.requests.with_mut(|link| link.waiters.remove(&response.request_seq)).map(|waiter| drop(waiter.send(response))); }

    pub(crate) async fn respond(&self, asked: &messages::Request, refusal: Option<String>) -> Result<(), DerangError> {
        self.send(Message::Response(Response { seq: 0, request_seq: asked.seq, success: refusal.is_none(), command: asked.command.clone(), body: None, message: refusal }), None).await.map(drop)
    }

    async fn send(&self, mut message: Message, waiter: Option<oneshot::Sender<Response>>) -> Result<u64, DerangError> {
        let died = |source| DerangError::Died { suspension: None, source };
        let sender = self.0.requests.lock().outgoing.clone().map_err(died)?;
        let reserved = sender.reserve_owned().await.map_err(|_| died(self.cause()))?;
        self.0.requests.with_mut(|link| {
            link.outgoing.as_ref().map_err(|source| died(source.clone()))?;
            let seq = link.sequence();
            match &mut message {
                Message::Request(request) => request.seq = seq,
                Message::Response(response) => response.seq = seq,
                Message::Event(_) => (),
            }
            link.waiters.extend(waiter.map(|waiter| (seq, waiter)));
            drop(reserved.send(message));
            Ok(seq)
        })
    }

    pub(crate) fn is_closed(&self) -> bool { self.0.requests.lock().outgoing.as_ref().map_or(true, mpsc::Sender::is_closed) }

    pub(crate) async fn closed(&self) -> Option<Arc<io::Error>> {
        self.0.closed.cancelled().await;
        self.cause()
    }

    pub(crate) async fn disconnect(&self, terminate_debuggee: Option<bool>, suspend_debuggee: Option<bool>) -> Result<(), DerangError> {
        self.request::<Disconnect>(DisconnectArguments { restart: Some(false), terminate_debuggee, suspend_debuggee }).await
    }

    pub(crate) fn close(&self, cause: Option<Arc<io::Error>>) {
        self.0.requests.with_mut(|link| link.close(cause));
        self.0.closed.cancel();
    }

    fn cause(&self) -> Option<Arc<io::Error>> { self.0.requests.lock().outgoing.as_ref().err().cloned().flatten() }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn decoded<T>(input: &[u8]) -> Result<T, serde_path_to_error::Error<serde_json::Error>>
where T: DeserializeOwned {
    let (mut decoder, mut track) = (serde_json::Deserializer::from_slice(input), serde_path_to_error::Track::new());
    T::deserialize(serde_path_to_error::Deserializer::new(&mut decoder, &mut track))
        .and_then(|value| decoder.end().map(|()| value))
        .map_err(|error| serde_path_to_error::Error::new(track.path(), error))
}
