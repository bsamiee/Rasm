use core::future::ready;
use core::iter;

use futures::{SinkExt as _, StreamExt as _, TryStreamExt as _, future, stream};
use serde::Deserialize;
use serde_json::{Value, json};
use tokio::net::TcpStream;
use tokio_tungstenite::WebSocketStream;
use tokio_tungstenite::tungstenite::{Message, Utf8Bytes};
use tokio_util::sync::CancellationToken;

use super::{Entry, UxpError, decode, text, texts};

// --- [VALUES] --------------------------------------------------------------------------

const RELAY: i32 = i32::MAX;
const DISABLE: i32 = RELAY - 1;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Default, Deserialize)]
enum Method {
    #[serde(rename = "Runtime.runIfWaitingForDebugger")]
    RunIfWaitingForDebugger,
    #[serde(rename = "Runtime.executionContextDestroyed")]
    ExecutionContextDestroyed,
    #[serde(rename = "Debugger.scriptParsed")]
    ScriptParsed,
    #[serde(rename = "Debugger.paused")]
    Paused,
    #[serde(rename = "Debugger.resumed")]
    Resumed,
    #[default]
    #[serde(other)]
    Other,
}

#[derive(Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
enum Reason {
    Instrumentation,
    #[default]
    #[serde(other)]
    Other,
}

#[derive(Debug, Default, Deserialize)]
#[serde(default)]
struct Params {
    reason: Reason,
}

#[derive(Debug, Deserialize)]
struct Rejected {
    message: String,
}

#[derive(Debug, Default, Deserialize)]
#[serde(default)]
struct Inspected {
    id: Option<i32>,
    method: Method,
    params: Params,
    error: Option<Rejected>,
}

#[derive(Clone, Copy)]
enum Direction {
    Runtime,
    Debugger,
}

#[derive(Debug)]
enum Run {
    Held { events: Vec<Utf8Bytes>, reload: Option<CancellationToken> },
    Replaced,
    Debugged,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) async fn start(runtime: &mut WebSocketStream<TcpStream>, entry: &Entry<'_>) -> Result<(), UxpError> {
    let enable = command("Debugger.enable", &json!({}));
    let release = command("Runtime.runIfWaitingForDebugger", &json!({}));
    let (first, second, instrumented) = match entry {
        Entry::Script { .. } => (enable, release, None),
        Entry::Plugin => (release, enable, Some(command("Debugger.setInstrumentationBreakpoint", &json!({ "instrumentation": "beforeScriptWithSourceMapExecution" })))),
    };
    Ok(runtime.send_all(&mut stream::iter(iter::chain([first, second], instrumented)).map(Ok)).await?)
}

pub(super) async fn relay(runtime: &mut WebSocketStream<TcpStream>, debugger: &mut WebSocketStream<TcpStream>, on_reload: Option<CancellationToken>) -> Result<(), UxpError> {
    let resume = || command("Debugger.resume", &json!({}));
    let answer = |id: Option<i32>| text(&json!({ "id": id, "result": {} }));
    let relay = async |run, direction, message: Utf8Bytes, host: &mut WebSocketStream<TcpStream>, client: &mut WebSocketStream<TcpStream>| {
        let inspected = decode("DevTools protocol message", &message)?;
        let next = match (run, direction, inspected) {
            (run @ (Run::Held { .. } | Run::Replaced | Run::Debugged), Direction::Runtime, Inspected { id: Some(RELAY), .. })
            | (run @ Run::Replaced, Direction::Runtime, Inspected { method: Method::Resumed, .. }) => run,
            (Run::Held { mut events, reload }, Direction::Runtime, Inspected { method: method @ (Method::ScriptParsed | Method::Paused | Method::Resumed), params: Params { reason }, .. }) => {
                events.push(message);
                Run::Held { events, reload: reload.filter(|_| !matches!((method, reason), (Method::Paused, Reason::Instrumentation))) }
            }
            (Run::Replaced, Direction::Runtime, Inspected { method: Method::Paused, .. }) => {
                host.send(resume()).await?;
                Run::Replaced
            }
            (Run::Replaced, Direction::Runtime, Inspected { method: Method::ExecutionContextDestroyed, .. }) => Run::Debugged,
            (Run::Held { reload: Some(reload), .. }, Direction::Debugger, Inspected { id, method: Method::RunIfWaitingForDebugger, .. }) => {
                let (acknowledged, resumed) = future::join(client.send(answer(id)), host.send(resume())).await;
                acknowledged.and(resumed)?;
                reload.cancel();
                Run::Replaced
            }
            (Run::Held { events, .. }, Direction::Debugger, Inspected { id, method: Method::RunIfWaitingForDebugger, .. }) => {
                client.send_all(&mut stream::iter(iter::chain([answer(id)], events.into_iter().map(Message::Text)).map(Ok))).await?;
                Run::Debugged
            }
            (run @ (Run::Replaced | Run::Debugged), Direction::Debugger, Inspected { id, method: Method::RunIfWaitingForDebugger, .. }) => {
                client.send(answer(id)).await?;
                run
            }
            (
                run @ (Run::Held { .. } | Run::Replaced | Run::Debugged),
                direction @ (Direction::Runtime | Direction::Debugger),
                Inspected { method: Method::RunIfWaitingForDebugger | Method::ExecutionContextDestroyed | Method::ScriptParsed | Method::Paused | Method::Resumed | Method::Other, .. },
            ) => {
                let destination = match direction {
                    Direction::Runtime => client,
                    Direction::Debugger => host,
                };
                destination.send(Message::Text(message)).await?;
                run
            }
        };
        Ok::<_, UxpError>(next)
    };

    let initial = Run::Held { events: Vec::new(), reload: on_reload };
    stream::try_unfold((initial, runtime, debugger), async |(state, host, client)| {
        let (direction, frame) = tokio::select! {
            frame = host.next() => (Direction::Runtime, frame.transpose()?),
            frame = client.next() => (Direction::Debugger, frame.transpose()?),
        };
        let next = match frame {
            Some(Message::Text(message)) => Some(relay(state, direction, message, host, client).await?),
            Some(_) => Some(state),
            None => None,
        };
        Ok::<_, UxpError>(next.map(|updated| ((), (updated, host, client))))
    })
    .try_for_each(|()| ready(Ok(())))
    .await
}

pub(super) async fn disable(runtime: &mut WebSocketStream<TcpStream>) -> Result<(), UxpError> {
    runtime.send(text(&json!({ "id": DISABLE, "method": "Debugger.disable" }))).await?;
    let disabling = texts(&mut *runtime).and_then(|raw| ready(decode::<Inspected>("DevTools protocol message", &raw))).try_filter(|reply| ready(reply.id == Some(DISABLE))).try_next().await?;
    disabling.ok_or(UxpError::Closed)?.error.map_or(Ok(()), |error| Err(UxpError::Disable { message: error.message }))?;
    Ok(runtime.close(None).await?)
}

fn command(method: &str, params: &Value) -> Message { text(&json!({ "id": RELAY, "method": method, "params": params })) }
