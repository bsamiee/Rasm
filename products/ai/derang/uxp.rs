use core::future::ready;
use core::iter;
use core::net::{Ipv4Addr, SocketAddr};
use core::time::Duration;
use std::error::Report;
use std::io;

use camino::Utf8Path;
use futures::future::OptionFuture;
use futures::{SinkExt as _, Stream, StreamExt as _, TryStreamExt as _};
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use serde::de::{DeserializeOwned, IgnoredAny};
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value, json};
use serde_with::{DisplayFromStr, OneOrMany, PickFirst, serde_as};
use tokio::net::{TcpListener, TcpStream};
use tokio::time;
use tokio_tungstenite::tungstenite::{self, Message};
use tokio_tungstenite::{WebSocketStream, accept_async, client_async};
use tokio_util::task::TaskTracker;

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

#[derive(Debug, Deserialize)]
struct Answered {
    id: Option<i32>,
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
    async fn connected(address: SocketAddr, wanted: Vec<String>) -> Result<Self, UxpError> {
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
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn text(message: &Value) -> Message { Message::text(message.to_string()) }

fn decoded<T>(subject: &str, text: &str) -> Result<T, UxpError>
where T: DeserializeOwned {
    serde_path_to_error::deserialize(&mut serde_json::Deserializer::from_str(text)).map_err(|source| UxpError::Decoded { subject: subject.to_owned(), source })
}

fn frames(socket: &mut WebSocketStream<TcpStream>) -> impl Stream<Item = Result<Frame, UxpError>> + Unpin {
    socket.map_err(UxpError::from).try_filter_map(|message| {
        ready(match message {
            Message::Text(text) => decoded("UXP Developer Tools frame", &text).map(Some),
            Message::Binary(_) | Message::Ping(_) | Message::Pong(_) | Message::Close(_) | Message::Frame(_) => Ok(None),
        })
    })
}

pub(crate) fn scripted(target: &Utf8Path) -> Option<(&'static str, &Utf8Path, &str)> {
    let (_, app) = [("idjs", "ID"), ("psjs", "PS")].into_iter().find(|&(extension, _)| target.extension() == Some(extension))?;
    Some((app, target.parent()?, target.file_name()?))
}

pub(crate) async fn attached(target: &Utf8Path, tracker: &TaskTracker) -> Result<SocketAddr, UxpError> {
    const ANSWERED: Duration = Duration::from_secs(20);
    const PORT: u16 = 14_001;
    const RELEASE: i32 = i32::MAX;
    let script = scripted(target);
    let (action, wanted, fields) = if let Some((app, folder, name)) = script {
        ("runScript", vec![app.to_owned()], json!({ "params": { "provider": { "type": "disk", "path": folder }, "fileName": name, "userArgs": [] } }))
    } else {
        let path = target.join("manifest.json");
        let Manifest { host } = decoded(path.as_str(), &fs_err::tokio::read_to_string(&path).await?)?;
        ("load", host.into_iter().map(|host| host.app).collect(), json!({ "params": { "provider": { "type": "disk", "path": target } }, "breakOnStart": false }))
    };
    let preferences = dirs::config_dir().map(|folder| folder.join("Adobe").join("Adobe UXP Developer Tool").join("app_prefs.json"));
    let written = match OptionFuture::from(preferences.as_ref().map(fs_err::tokio::read_to_string)).await.transpose() {
        Err(error) if error.kind() == io::ErrorKind::NotFound => None,
        read => read?,
    };
    let stated = written.zip(preferences).map(|(text, path)| decoded::<Preferences>(&path.display().to_string(), &text)).transpose()?;
    let port = stated.and_then(|held| held.port).unwrap_or(PORT);
    let address = SocketAddr::from((Ipv4Addr::LOCALHOST, port));
    let opened = async {
        let mut service = Service::connected(address, wanted).await?;
        let Loaded { plugin_session_id } = service.request(action, fields).await?;
        let Debugged { wsdebug_url } = service.request("debug", json!({ "pluginSessionId": plugin_session_id })).await?;
        let (host, _) = client_async(wsdebug_url.replacen("ws=", "ws://", 1), TcpStream::connect(address).await?).await?;
        Ok::<_, UxpError>((service, plugin_session_id, host))
    };
    let (mut service, session, host) = time::timeout(ANSWERED, opened).await.map_err(|source| UxpError::Unanswered { limit: ANSWERED, source })??;
    let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await?;
    let served = listener.local_addr()?;
    let loaded = script.is_none();
    drop(tracker.spawn(async move {
        let released = |message: &Message| message.to_text().is_ok_and(|text| decoded::<Answered>("CDP message", text).is_ok_and(|answered| answered.id == Some(RELEASE)));
        let relay = async {
            let accepted = time::timeout(ANSWERED, listener.accept()).await;
            let (stream, _) = accepted.map_err(|source| UxpError::Unanswered { limit: ANSWERED, source })??;
            let (debugger, requests) = accept_async(stream).await?.split();
            let (mut inspected, answers) = host.split();
            inspected.send(text(&json!({ "id": RELEASE, "method": "Runtime.runIfWaitingForDebugger" }))).await?;
            let mut requests = requests.try_filter(|message| ready(!message.is_close()));
            tokio::select! {
                ended = answers.try_filter(|message| ready(!message.is_close() && !released(message))).forward(debugger) => return Ok(ended?),
                left = inspected.send_all(&mut requests) => left?,
            }
            inspected.send(text(&json!({ "id": RELEASE, "method": "Debugger.disable" }))).await?;
            Ok(inspected.close().await?)
        };
        let relayed = tokio::select! {
            ended = relay => ended,
            closed = frames(&mut service.socket).try_for_each(|_| ready(Ok(()))) => closed,
        };
        let unloaded = OptionFuture::from(loaded.then(|| service.request::<IgnoredAny>("unload", json!({ "pluginSessionId": session })))).await;
        for error in iter::chain(relayed.err(), unloaded.transpose().err()) {
            tracing::warn!({ EXCEPTION_MESSAGE } = %Report::new(error), "UXP session ended with a failure");
        }
    }));
    Ok(served)
}
