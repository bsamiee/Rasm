use core::future::ready;
use core::mem;
use core::net::{Ipv4Addr, SocketAddr};
use core::time::Duration;
use std::error::Report;
use std::io;

use camino::Utf8Path;
use futures::future::OptionFuture;
use futures::stream::FusedStream as _;
use futures::{SinkExt as _, Stream, StreamExt as _, TryStreamExt as _, stream};
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use serde::de::{DeserializeOwned, IgnoredAny};
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value, json};
use serde_with::{DisplayFromStr, OneOrMany, PickFirst, serde_as};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::oneshot;
use tokio::time;
use tokio_tungstenite::tungstenite::{self, Message, Utf8Bytes};
use tokio_tungstenite::{WebSocketStream, accept_async, client_async};
use tokio_util::sync::CancellationToken;
use tokio_util::task::TaskTracker;

// --- [CONSTANTS] -----------------------------------------------------------------------

const RELAY: i32 = i32::MAX;

// --- [MODELS] --------------------------------------------------------------------------

#[serde_as]
#[derive(Debug, Deserialize)]
struct Preferences {
    #[serde_as(as = "Option<PickFirst<(_, DisplayFromStr)>>")]
    #[serde(default)]
    port: Option<u16>,
}

#[serde_as]
#[derive(Debug, Deserialize)]
struct Manifest {
    #[serde_as(as = "OneOrMany<_>")]
    host: Vec<Host>,
}

#[derive(Debug, Deserialize)]
struct Host {
    app: String,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Runtime {
    app_id: String,
}

#[derive(Debug, Deserialize)]
#[serde(tag = "command", rename_all = "camelCase")]
enum Frame {
    DidAddRuntimeClient {
        id: u64,
        app: Runtime,
    },
    DidCompleteConnection,
    #[serde(rename_all = "camelCase")]
    Reply {
        request_id: u64,
        #[serde(default)]
        error: String,
        #[serde(flatten)]
        answer: Map<String, Value>,
    },
    #[serde(other)]
    Other,
}

#[derive(Debug, Serialize)]
#[serde(tag = "command")]
struct Plugin {
    action: &'static str,
    #[serde(flatten)]
    fields: Value,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Loaded {
    plugin_session_id: String,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Debugged {
    wsdebug_url: String,
}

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

#[derive(Debug, Default, Deserialize)]
#[serde(default)]
struct Inspected {
    id: Option<i32>,
    method: Method,
    params: Params,
}

#[derive(Debug)]
enum Run {
    Held(Vec<Utf8Bytes>),
    Replaced,
    Debugged,
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
pub(crate) enum UxpError {
    #[error("UXP Developer Tools connection")]
    Connection(#[from] tungstenite::Error),
    #[error("UXP Developer Tools connection")]
    Io(#[from] io::Error),
    #[error("UXP Developer Tools unanswered within {limit:?}")]
    Unanswered { limit: Duration, source: time::error::Elapsed },
    #[error("UXP Developer Tools closed the connection")]
    Closed,
    #[error("{action} refused: {error}")]
    Refused { action: &'static str, error: String },
    #[error("hosts {} unconnected, connected {}", wanted.join(", "), connected.join(", "))]
    Host { wanted: Vec<String>, connected: Vec<String> },
    #[error("{subject}")]
    Decoded { subject: String, source: serde_path_to_error::Error<serde_json::Error> },
}

// --- [SERVICES] ------------------------------------------------------------------------

struct Service {
    socket: WebSocketStream<TcpStream>,
    client: u64,
    requests: u64,
}

impl Service {
    async fn connect(address: SocketAddr, wanted: Vec<String>) -> Result<Self, UxpError> {
        let (mut socket, _) = client_async(format!("ws://{address}/socket/cli"), TcpStream::connect(address).await?).await?;
        let listed = frames(&mut socket).try_take_while(|frame| ready(Ok(!matches!(frame, Frame::DidCompleteConnection))));
        let clients = listed
            .try_filter_map(|frame| {
                ready(Ok(match frame {
                    Frame::DidAddRuntimeClient { id, app } => Some((app.app_id, id)),
                    Frame::DidCompleteConnection | Frame::Reply { .. } | Frame::Other => None,
                }))
            })
            .try_collect::<Vec<_>>()
            .await?;
        match clients.iter().find(|(app, _)| wanted.contains(app)) {
            Some(&(_, client)) => Ok(Self { socket, client, requests: 0 }),
            None => Err(UxpError::Host { wanted, connected: clients.into_iter().map(|(app, _)| app).collect() }),
        }
    }

    async fn request<T>(&mut self, action: &'static str, fields: Value) -> Result<T, UxpError>
    where T: DeserializeOwned {
        self.requests += 1;
        let asked = self.requests;
        self.socket.send(text(&json!({ "command": "proxy", "clientId": self.client, "requestId": asked, "message": Plugin { action, fields } }))).await?;
        let mut replies = frames(&mut self.socket).try_filter_map(|frame| {
            ready(Ok(match frame {
                Frame::Reply { request_id, error, answer } if request_id == asked => Some((error, answer)),
                Frame::DidAddRuntimeClient { .. } | Frame::DidCompleteConnection | Frame::Reply { .. } | Frame::Other => None,
            }))
        });
        let (error, answer) = replies.try_next().await?.ok_or(UxpError::Closed)?;
        if error.is_empty() {
            serde_path_to_error::deserialize(Value::Object(answer)).map_err(|source| UxpError::Decoded { subject: action.to_owned(), source })
        } else {
            Err(UxpError::Refused { action, error })
        }
    }

    async fn inspect(&mut self, session: &str) -> Result<WebSocketStream<TcpStream>, UxpError> {
        let Debugged { wsdebug_url } = self.request("debug", json!({ "pluginSessionId": session })).await?;
        let stream = TcpStream::connect(self.socket.get_ref().peer_addr()?).await?;
        let (host, _) = client_async(wsdebug_url.replacen("ws=", "ws://", 1), stream).await?;
        Ok(host)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn text(message: &Value) -> Message { Message::text(message.to_string()) }

async fn answered<T>(waiting: impl Future<Output = Result<T, UxpError>>) -> Result<T, UxpError> {
    const ANSWERED: Duration = Duration::from_secs(20);
    time::timeout(ANSWERED, waiting).await.map_err(|source| UxpError::Unanswered { limit: ANSWERED, source })?
}

fn report(error: UxpError) {
    tracing::warn!({ EXCEPTION_MESSAGE } = %Report::new(error), "UXP session ended with a failure");
}

fn decode<T>(subject: &str, text: &str) -> Result<T, UxpError>
where T: DeserializeOwned {
    serde_path_to_error::deserialize(&mut serde_json::Deserializer::from_str(text)).map_err(|source| UxpError::Decoded { subject: subject.to_owned(), source })
}

fn texts(socket: &mut WebSocketStream<TcpStream>) -> impl Stream<Item = Result<Utf8Bytes, UxpError>> + Unpin {
    socket.map_err(UxpError::from).try_filter_map(|message| {
        ready(Ok(match message {
            Message::Text(text) => Some(text),
            Message::Binary(_) | Message::Ping(_) | Message::Pong(_) | Message::Close(_) | Message::Frame(_) => None,
        }))
    })
}

fn frames(socket: &mut WebSocketStream<TcpStream>) -> impl Stream<Item = Result<Frame, UxpError>> + Unpin { texts(socket).and_then(|text| ready(decode("UXP Developer Tools frame", &text))) }

pub(crate) fn script_host(target: &Utf8Path) -> Option<(&'static str, &Utf8Path, &str)> {
    let (_, app) = [("idjs", "ID"), ("psjs", "PS")].into_iter().find(|&(extension, _)| target.extension() == Some(extension))?;
    Some((app, target.parent()?, target.file_name()?))
}

fn request(method: &str, params: &Value) -> Message { text(&json!({ "id": RELAY, "method": method, "params": params })) }

async fn relay(listener: TcpListener, host: &mut WebSocketStream<TcpStream>, reload: Option<&CancellationToken>) -> Result<(), UxpError> {
    let mut debugger = answered(async {
        let (stream, _) = listener.accept().await?;
        Ok(accept_async(stream).await?)
    })
    .await?;
    let inspect = |message: &Utf8Bytes| decode::<Inspected>("DevTools protocol message", message);
    let (mut paused, mut entered) = (reload.is_some(), false);
    let mut run = Run::Held(Vec::new());
    loop {
        tokio::select! {
            answered = async { texts(host).try_next().await } => {
                let Some(message) = answered? else { return Ok(()) };
                let inspected = inspect(&message)?;
                paused |= matches!(inspected.method, Method::Paused);
                entered |= matches!(inspected, Inspected { method: Method::Paused, params: Params { reason: Reason::Instrumentation }, .. });
                match (&mut run, inspected) {
                    (Run::Held(_) | Run::Replaced | Run::Debugged, Inspected { id: Some(RELAY), .. }) | (Run::Replaced, Inspected { method: Method::Resumed, .. }) => {}
                    (Run::Held(events), Inspected { method: Method::ScriptParsed | Method::Paused | Method::Resumed, .. }) => events.push(message),
                    (Run::Replaced, Inspected { method: Method::Paused, .. }) => host.send(request("Debugger.resume", &json!({}))).await?,
                    (Run::Replaced, Inspected { method: Method::ExecutionContextDestroyed, .. }) => run = Run::Debugged,
                    (Run::Held(_) | Run::Replaced | Run::Debugged, Inspected { .. }) => debugger.send(Message::Text(message)).await?,
                }
            }
            asked = async { texts(&mut debugger).try_next().await }, if paused => {
                let Some(message) = asked? else { return Ok(()) };
                let Inspected { id, method: Method::RunIfWaitingForDebugger, .. } = inspect(&message)? else {
                    host.send(Message::Text(message)).await?;
                    continue;
                };
                debugger.send(text(&json!({ "id": id, "result": {} }))).await?;
                let Run::Held(events) = mem::replace(&mut run, Run::Debugged) else { continue };
                match reload.filter(|_| !entered) {
                    Some(reload) => {
                        run = Run::Replaced;
                        host.send(request("Debugger.resume", &json!({}))).await?;
                        reload.cancel();
                    }
                    None => debugger.send_all(&mut stream::iter(events).map(|event| Ok(Message::Text(event)))).await?,
                }
            }
        }
    }
}

async fn serve(service: &mut Service, session: &str, listener: TcpListener, loaded: bool, opened: &mut Option<oneshot::Sender<Result<(), UxpError>>>) -> Result<(), UxpError> {
    let mut host = answered(service.inspect(session)).await?;
    let reload = CancellationToken::new();
    let running = async {
        let (enable, release) = (request("Debugger.enable", &json!({})), request("Runtime.runIfWaitingForDebugger", &json!({})));
        let instrumented = request("Debugger.setInstrumentationBreakpoint", &json!({ "instrumentation": "beforeScriptWithSourceMapExecution" }));
        let start = if loaded { vec![release, enable, instrumented] } else { vec![enable, release] };
        answered(async { Ok(host.send_all(&mut stream::iter(start).map(Ok)).await?) }).await?;
        if opened.take().is_none_or(|ready| ready.send(Ok(())).is_err()) {
            return Ok(());
        }
        let serving = async {
            if let Some(closed) = reload.run_until_cancelled(frames(&mut service.socket).try_for_each(|_| ready(Ok(())))).await {
                return closed;
            }
            let IgnoredAny = answered(service.request("reload", json!({ "pluginSessionId": session }))).await?;
            frames(&mut service.socket).try_for_each(|_| ready(Ok(()))).await
        };
        tokio::select! {
            ended = relay(listener, &mut host, loaded.then_some(&reload)) => ended,
            closed = serving => closed,
        }
    }
    .await;
    if !host.is_terminated() {
        let released = answered(async {
            host.send(request("Debugger.disable", &json!({}))).await?;
            Ok(host.close(None).await?)
        })
        .await;
        if let Err(error) = released {
            report(error);
        }
    }
    running
}

pub(crate) async fn attach(target: &Utf8Path, tracker: &TaskTracker) -> Result<SocketAddr, UxpError> {
    const PORT: u16 = 14_001;
    let script = script_host(target);
    let loaded = script.is_none();
    let (action, wanted, fields) = if let Some((app, folder, name)) = script {
        ("runScript", vec![app.to_owned()], json!({ "params": { "provider": { "type": "disk", "path": folder }, "fileName": name, "userArgs": [] } }))
    } else {
        let path = target.join("manifest.json");
        let Manifest { host } = decode(path.as_str(), &fs_err::tokio::read_to_string(&path).await?)?;
        ("load", host.into_iter().map(|host| host.app).collect(), json!({ "params": { "provider": { "type": "disk", "path": target } }, "breakOnStart": false }))
    };
    let preferences = dirs::config_dir().map(|folder| folder.join("Adobe").join("Adobe UXP Developer Tool").join("app_prefs.json"));
    let written = match OptionFuture::from(preferences.as_ref().map(fs_err::tokio::read_to_string)).await.transpose() {
        Err(error) if error.kind() == io::ErrorKind::NotFound => None,
        read => read?,
    };
    let stated = written.zip(preferences).map(|(text, path)| decode::<Preferences>(&path.display().to_string(), &text)).transpose()?;
    let port = stated.and_then(|held| held.port).unwrap_or(PORT);
    let address = SocketAddr::from((Ipv4Addr::LOCALHOST, port));
    let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await?;
    let served = listener.local_addr()?;
    let (notify, pending) = oneshot::channel();
    drop(tracker.spawn(async move {
        let mut opened = Some(notify);
        let run = async {
            let (mut service, session) = answered(async {
                let mut service = Service::connect(address, wanted).await?;
                let Loaded { plugin_session_id } = service.request(action, fields).await?;
                Ok((service, plugin_session_id))
            })
            .await?;
            let relayed = serve(&mut service, &session, listener, loaded, &mut opened).await;
            if loaded {
                answered(service.request::<IgnoredAny>("unload", json!({ "pluginSessionId": session }))).await.map_or_else(report, drop);
            }
            relayed
        }
        .await;
        if let Err(error) = run {
            match opened {
                Some(ready) =>
                    if let Err(Err(error)) = ready.send(Err(error)) {
                        report(error);
                    },
                None => report(error),
            }
        }
    }));
    pending.await.map_err(|oneshot::error::RecvError { .. }| UxpError::Closed)??;
    Ok(served)
}
