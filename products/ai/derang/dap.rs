use core::str;
use core::sync::atomic::{AtomicI64, Ordering};
use std::collections::BTreeMap;
use std::io;
use std::sync::Arc;
use std::sync::nonpoison::Mutex;

use bytes::{Buf as _, BytesMut};
use futures::{SinkExt as _, StreamExt as _};
use serde::Deserialize;
use serde::de::DeserializeOwned;
use serde_json::{Value, json};
use tokio::io::{AsyncRead, AsyncWrite};
use tokio::sync::{mpsc, oneshot};
use tokio_util::codec::{Decoder, Encoder, FramedRead, FramedWrite};
use tokio_util::task::TaskTracker;

// --- [CONSTANTS] -----------------------------------------------------------------------

const SEPARATOR: &[u8] = b"\r\n\r\n";
const LENGTH: &str = "Content-Length:";

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Deserialize)]
#[serde(tag = "type", rename_all = "lowercase")]
pub(crate) enum Incoming {
    Response {
        request_seq: i64,
        success: bool,
        command: String,
        #[serde(default)]
        message: Option<String>,
        #[serde(default)]
        body: Option<Value>,
    },
    Event {
        event: String,
        #[serde(default)]
        body: Option<Value>,
    },
    Request {
        seq: i64,
        command: String,
        #[serde(default)]
        arguments: Option<Value>,
    },
}

#[derive(Debug, Clone)]
pub(crate) enum Notice {
    Event { event: String, body: Value },
    Request { seq: i64, command: String, arguments: Value },
    Closed { cause: String },
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, Clone, thiserror::Error)]
pub(crate) enum DapError {
    #[error("adapter refused {command}: {message}")]
    Refused { command: String, message: String },
    #[error("adapter closed: {cause}")]
    Closed { cause: String },
    #[error("undecodable {command} answer: {detail}")]
    Body { command: String, detail: String },
}

// --- [SERVICES] ------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, Default)]
pub(crate) struct Framing;

impl Decoder for Framing {
    type Error = io::Error;
    type Item = Incoming;

    fn decode(&mut self, src: &mut BytesMut) -> Result<Option<Incoming>, io::Error> {
        let Some(end) = memchr::memmem::find(src, SEPARATOR) else { return Ok(None) };
        let header = str::from_utf8(src.get(..end).unwrap_or_default()).map_err(io::Error::other)?;
        let length = header
            .lines()
            .find_map(|line| line.strip_prefix(LENGTH))
            .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidData, format!("frame header holds no {LENGTH}: {header}")))?
            .trim()
            .parse::<usize>()
            .map_err(io::Error::other)?;
        let start = end.saturating_add(SEPARATOR.len());
        let total = start.saturating_add(length);
        if src.len() < total {
            src.reserve(total.saturating_sub(src.len()));
            return Ok(None);
        }
        src.advance(start);
        let body = src.split_to(length);
        serde_path_to_error::deserialize(&mut serde_json::Deserializer::from_slice(&body)).map(Some).map_err(io::Error::other)
    }
}

impl Encoder<Value> for Framing {
    type Error = io::Error;

    fn encode(&mut self, item: Value, dst: &mut BytesMut) -> Result<(), io::Error> {
        let body = serde_json::to_vec(&item).map_err(io::Error::other)?;
        dst.extend_from_slice(format!("{LENGTH} {}\r\n\r\n", body.len()).as_bytes());
        dst.extend_from_slice(&body);
        Ok(())
    }
}

type Waiting = BTreeMap<i64, oneshot::Sender<Result<Value, DapError>>>;

#[derive(Debug, Clone)]
pub(crate) struct Connection {
    outgoing: mpsc::UnboundedSender<Value>,
    waiting: Arc<Mutex<Waiting>>,
    sequence: Arc<AtomicI64>,
}

impl Connection {
    pub(crate) fn open<R, W>(reader: R, writer: W, tracker: &TaskTracker) -> (Self, mpsc::UnboundedReceiver<Notice>)
    where
        R: AsyncRead + Send + Unpin + 'static,
        W: AsyncWrite + Send + Unpin + 'static,
    {
        let (outgoing, mut queued) = mpsc::unbounded_channel::<Value>();
        let (notices, received) = mpsc::unbounded_channel();
        let waiting = Arc::new(Mutex::new(Waiting::new()));
        let mut sink = FramedWrite::new(writer, Framing);
        tracker.spawn(async move { drop(sink.send_all(&mut futures::stream::poll_fn(move |context| queued.poll_recv(context)).map(Ok)).await) });
        let pending = Arc::clone(&waiting);
        tracker.spawn(async move {
            let mut frames = FramedRead::new(reader, Framing);
            let cause = loop {
                match frames.next().await {
                    Some(Ok(incoming)) => deliver(&pending, &notices, incoming),
                    Some(Err(error)) => break error.to_string(),
                    None => break "end of stream".to_owned(),
                }
            };
            let orphans = pending.with_mut(core::mem::take);
            for responder in orphans.into_values() {
                drop(responder.send(Err(DapError::Closed { cause: cause.clone() })));
            }
            drop(notices.send(Notice::Closed { cause }));
        });
        (Self { outgoing, waiting, sequence: Arc::new(AtomicI64::new(1)) }, received)
    }

    pub(crate) fn send(&self, command: &str, arguments: Value) -> oneshot::Receiver<Result<Value, DapError>> {
        let seq = self.sequence.fetch_add(1, Ordering::Relaxed);
        let (responder, answered) = oneshot::channel();
        self.waiting.with_mut(|held| held.insert(seq, responder));
        let mut message = json!({ "seq": seq, "type": "request", "command": command });
        message["arguments"] = compact(arguments);
        if self.outgoing.send(message).is_err()
            && let Some(waiter) = self.waiting.with_mut(|held| held.remove(&seq))
        {
            drop(waiter.send(Err(DapError::Closed { cause: "the writer ended".to_owned() })));
        }
        answered
    }

    pub(crate) async fn request<T>(&self, command: &str, arguments: Value) -> Result<T, DapError>
    where T: DeserializeOwned {
        let body = self.send(command, arguments).await.map_err(|_| DapError::Closed { cause: "no answer before the reader ended".to_owned() })??;
        serde_path_to_error::deserialize(body).map_err(|error| DapError::Body { command: command.to_owned(), detail: error.to_string() })
    }

    pub(crate) fn respond(&self, request_seq: i64, command: &str, outcome: &Result<Value, String>) {
        let seq = self.sequence.fetch_add(1, Ordering::Relaxed);
        let message = match outcome {
            Ok(body) => json!({ "seq": seq, "type": "response", "request_seq": request_seq, "success": true, "command": command, "body": body }),
            Err(message) => json!({ "seq": seq, "type": "response", "request_seq": request_seq, "success": false, "command": command, "message": message }),
        };
        drop(self.outgoing.send(message));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn deliver(pending: &Mutex<Waiting>, notices: &mpsc::UnboundedSender<Notice>, incoming: Incoming) {
    match incoming {
        Incoming::Response { request_seq, success, command, message, body } => {
            let answer = if success { Ok(body.unwrap_or(Value::Null)) } else { Err(DapError::Refused { command, message: message.unwrap_or_default() }) };
            if let Some(waiter) = pending.with_mut(|held| held.remove(&request_seq)) {
                drop(waiter.send(answer));
            }
        }
        Incoming::Event { event, body } => drop(notices.send(Notice::Event { event, body: body.unwrap_or(Value::Null) })),
        Incoming::Request { seq, command, arguments } => drop(notices.send(Notice::Request { seq, command, arguments: arguments.unwrap_or(Value::Null) })),
    }
}

fn compact(value: Value) -> Value {
    match value {
        Value::Object(fields) => Value::Object(fields.into_iter().filter(|(_, field)| !field.is_null()).map(|(key, field)| (key, compact(field))).collect()),
        Value::Array(items) => Value::Array(items.into_iter().map(compact).collect()),
        other @ (Value::Null | Value::Bool(_) | Value::Number(_) | Value::String(_)) => other,
    }
}
