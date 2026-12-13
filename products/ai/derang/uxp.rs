use core::future::ready;
#[cfg(target_os = "macos")]
use core::mem::DropGuard;
use core::net::{Ipv4Addr, SocketAddr};
#[cfg(target_os = "macos")]
use core::num::NonZero;
use core::pin::pin;
use core::time::Duration;
use std::error::Report;
use std::io;
use std::path::PathBuf;
#[cfg(target_os = "macos")]
use std::sync::{Arc, Weak, nonpoison::Mutex};

#[cfg(target_os = "macos")]
use block2::RcBlock;
use camino::{Utf8Path, Utf8PathBuf};
use futures::future::OptionFuture;
use futures::stream::FusedStream as _;
use futures::{SinkExt as _, Stream, StreamExt as _, TryStreamExt as _, stream};
use itertools::{Either, Itertools as _};
#[cfg(target_os = "macos")]
use objc2::rc::Retained;
#[cfg(target_os = "macos")]
use objc2_app_kit::{NSRunningApplication, NSWorkspace, NSWorkspaceOpenConfiguration};
#[cfg(target_os = "macos")]
use objc2_foundation::{NSError, NSString};
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use serde::de::{DeserializeOwned, IgnoredAny};
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value, json};
use serde_with::{DisplayFromStr, OneOrMany, PickFirst, serde_as};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::oneshot;
use tokio::time;
#[cfg(target_os = "macos")]
use tokio_stream::wrappers::IntervalStream;
use tokio_tungstenite::tungstenite::{self, Message, Utf8Bytes};
use tokio_tungstenite::{WebSocketStream, accept_async, client_async};
use tokio_util::sync::CancellationToken;
use tokio_util::task::TaskTracker;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Boot {
    Running,
    Started,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Entry {
    Plugin,
    Script { app: &'static str, folder: Utf8PathBuf, name: String },
}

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

#[derive(Debug)]
enum Run {
    Held { events: Vec<Utf8Bytes>, entered: bool },
    Replaced,
    Debugged,
}

#[derive(Debug, Default)]
struct Connecting {
    confirmed: bool,
    selected: Option<u64>,
    connected: Vec<String>,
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
    #[cfg(target_os = "macos")]
    #[error("UXP Developer Tools is not installed")]
    Uninstalled,
    #[cfg(target_os = "macos")]
    #[error("UXP Developer Tools did not start")]
    Unstarted { source: Option<Retained<NSError>> },
    #[error("Debugger.disable refused: {message}")]
    Disable { message: String },
    #[error("hosts {} unconnected, connected {}", wanted.iter().format(", "), connected.iter().format(", "))]
    Host { wanted: Vec<String>, connected: Vec<String> },
    #[error("{subject}")]
    Decoded { subject: String, source: serde_path_to_error::Error<serde_json::Error> },
}

// --- [SERVICES] ------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub(crate) struct DeveloperTools {
    preferences: Option<PathBuf>,
    #[cfg(target_os = "macos")]
    launched: Arc<tokio::sync::Mutex<Weak<Retained<NSRunningApplication>>>>,
}

impl DeveloperTools {
    pub(crate) fn new(config: Option<PathBuf>) -> Self {
        Self {
            preferences: config.map(|folder| folder.join("Adobe").join("Adobe UXP Developer Tool").join("app_prefs.json")),
            #[cfg(target_os = "macos")]
            launched: Arc::default(),
        }
    }

    async fn connect(&self, #[cfg(target_os = "macos")] owned: &mut Option<Arc<Retained<NSRunningApplication>>>) -> Result<(TcpStream, Boot), UxpError> {
        const PORT: u16 = 14_001;
        #[cfg(target_os = "macos")]
        const BUNDLE: &str = "com.adobe.uxp.devtools.app";
        let written = match OptionFuture::from(self.preferences.as_ref().map(fs_err::tokio::read_to_string)).await.transpose() {
            Err(error) if error.kind() == io::ErrorKind::NotFound => None,
            read => read?,
        };
        let stated = written.zip(self.preferences.as_ref()).map(|(text, path)| decode::<Preferences>(&path.display().to_string(), &text)).transpose()?;
        let address = SocketAddr::from((Ipv4Addr::LOCALHOST, stated.and_then(|held| held.port).unwrap_or(PORT)));
        cfg_select! {
            target_os = "macos" => {
                let mut launched = self.launched.lock().await;
                *owned = launched.upgrade();
                match TcpStream::connect(address).await {
                    Ok(stream) => Ok((stream, owned.as_ref().map_or(Boot::Running, |_| Boot::Started))),
                    Err(error) if error.kind() == io::ErrorKind::ConnectionRefused => {
                        let starting = {
                            let bundle = NSString::from_str(BUNDLE);
                            NSRunningApplication::runningApplicationsWithBundleIdentifier(&bundle)
                                .is_empty()
                                .then(|| try bikeshed Result<_, UxpError> {
                                    let workspace = NSWorkspace::sharedWorkspace();
                                    let url = workspace.URLForApplicationWithBundleIdentifier(&bundle).ok_or(UxpError::Uninstalled)?;
                                    let options = NSWorkspaceOpenConfiguration::configuration();
                                    options.setActivates(false);
                                    options.setCreatesNewApplicationInstance(true);
                                    let (notify, opened) = oneshot::channel();
                                    let notify = Mutex::new(Some(notify));
                                    #[expect(unsafe_code, reason = "NSWorkspace completion passes unowned Objective-C pointers")]
                                    let completed = RcBlock::new(move |application: *mut NSRunningApplication, failure: *mut NSError| {
                                        let retained = unsafe { Retained::retain(application) }.map(|app| {
                                            DropGuard::new(app, |app: Retained<NSRunningApplication>| {
                                                app.terminate();
                                            })
                                        });
                                        let result = retained.ok_or_else(|| UxpError::Unstarted { source: unsafe { Retained::retain(failure) } });
                                        drop(notify.replace(None).map(|notify| notify.send(result)));
                                    });
                                    workspace.openApplicationAtURL_configuration_completionHandler(&url, &options, Some(&completed));
                                    opened
                                })
                                .transpose()?
                        };
                        OptionFuture::from(starting.map(async |opened| opened.await.map_err(|oneshot::error::RecvError { .. }| UxpError::Closed)?.map(DropGuard::dismiss)))
                            .await
                            .transpose()?
                            .map(Arc::new)
                            .into_iter()
                            .for_each(|app| {
                                *launched = Arc::downgrade(&app);
                                *owned = Some(app);
                            });
                        let attempts = IntervalStream::new(time::interval(Duration::from_millis(100))).then(|_| TcpStream::connect(address));
                        let settled = |attempt: &io::Result<TcpStream>| ready(!matches!(attempt, Err(refused) if refused.kind() == io::ErrorKind::ConnectionRefused));
                        let connected = pin!(attempts.filter(settled)).next().await.ok_or(UxpError::Closed)?;
                        Ok((connected?, Boot::Started))
                    }
                    Err(error) => Err(error.into()),
                }
            }
            _ => Ok((TcpStream::connect(address).await?, Boot::Running)),
        }
    }
}

struct Service {
    socket: WebSocketStream<TcpStream>,
    client: u64,
    requests: u64,
}

impl Service {
    async fn connect(stream: TcpStream, mut wanted: Vec<String>, boot: Boot) -> Result<Self, UxpError> {
        let address = stream.peer_addr()?;
        let (mut socket, _) = client_async(format!("ws://{address}/socket/cli"), stream).await?;
        let mut held = Connecting::default();
        let client = {
            let announcements = frames(&mut socket).map_ok(Some).chain(stream::iter([Ok(None)])).try_filter_map(|frame| {
                ready(match frame {
                    Some(Frame::DidAddRuntimeClient { id, app }) if wanted.contains(&app.app_id) =>
                        if held.confirmed {
                            Ok(Some(id))
                        } else {
                            held.selected.get_or_insert(id);
                            Ok(None)
                        },
                    Some(Frame::DidAddRuntimeClient { app, .. }) => {
                        held.connected.push(app.app_id);
                        Ok(None)
                    }
                    Some(Frame::DidCompleteConnection) if held.selected.is_some() => Ok(held.selected),
                    Some(Frame::DidCompleteConnection) if boot == Boot::Started => {
                        held.confirmed = true;
                        Ok(None)
                    }
                    Some(Frame::Reply { .. } | Frame::Other) => Ok(None),
                    Some(Frame::DidCompleteConnection) | None => Err(UxpError::Host { wanted: core::mem::take(&mut wanted), connected: core::mem::take(&mut held.connected) }),
                })
            });
            pin!(announcements).try_next().await?.ok_or(UxpError::Closed)?
        };
        Ok(Self { socket, client, requests: 0 })
    }

    async fn request<T>(&mut self, action: &'static str, fields: Value) -> Result<T, UxpError>
    where T: DeserializeOwned {
        self.requests = self.requests.strict_add(1);
        let asked = self.requests;
        self.socket.send(text(&json!({ "command": "proxy", "clientId": self.client, "requestId": asked, "message": Plugin { action, fields } }))).await?;
        let replies = frames(&mut self.socket).try_filter_map(|frame| {
            ready(Ok(match frame {
                Frame::Reply { request_id, error, answer } if request_id == asked => Some((error, answer)),
                Frame::DidAddRuntimeClient { .. } | Frame::DidCompleteConnection | Frame::Reply { .. } | Frame::Other => None,
            }))
        });
        let (error, answer) = pin!(replies).try_next().await?.ok_or(UxpError::Closed)?;
        error.is_empty().ok_or_else(|| UxpError::Refused { action, error })?;
        serde_path_to_error::deserialize(Value::Object(answer)).map_err(|source| UxpError::Decoded { subject: action.to_owned(), source })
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
    let mut input = serde_json::Deserializer::from_str(text);
    let mut track = serde_path_to_error::Track::new();
    T::deserialize(serde_path_to_error::Deserializer::new(&mut input, &mut track))
        .and_then(|value| input.end().map(|()| value))
        .map_err(|source| UxpError::Decoded { subject: subject.to_owned(), source: serde_path_to_error::Error::new(track.path(), source) })
}

fn texts(socket: impl Stream<Item = Result<Message, tungstenite::Error>> + Unpin) -> impl Stream<Item = Result<Utf8Bytes, UxpError>> + Unpin {
    socket.map_err(UxpError::from).try_filter_map(|message| {
        ready(Ok(match message {
            Message::Text(text) => Some(text),
            Message::Binary(_) | Message::Ping(_) | Message::Pong(_) | Message::Close(_) | Message::Frame(_) => None,
        }))
    })
}

fn frames(socket: &mut WebSocketStream<TcpStream>) -> impl Stream<Item = Result<Frame, UxpError>> + Unpin { texts(socket).and_then(|text| ready(decode("UXP Developer Tools frame", &text))) }

pub(crate) fn script_host(target: &Utf8Path) -> Entry {
    let app = [("idjs", "ID"), ("psjs", "PS")].into_iter().find_map(|(extension, app)| (target.extension() == Some(extension)).then_some(app));
    let script = app.zip(target.parent()).zip(target.file_name()).map(|((app, folder), name)| Entry::Script { app, folder: folder.to_owned(), name: name.to_owned() });
    script.unwrap_or(Entry::Plugin)
}

pub(crate) async fn attach(target: &Utf8Path, tracker: &TaskTracker, spawned: &TaskTracker, tools: &DeveloperTools) -> Result<SocketAddr, UxpError> {
    let request = |method: &str, params: &Value| text(&json!({ "id": RELAY, "method": method, "params": params }));
    let entry = script_host(target);
    let (action, wanted, fields) = match &entry {
        Entry::Script { app, folder, name } => ("runScript", vec![(*app).to_owned()], json!({ "params": { "provider": { "type": "disk", "path": folder }, "fileName": name, "userArgs": [] } })),
        Entry::Plugin => {
            let path = target.join("manifest.json");
            let Manifest { host } = decode(path.as_str(), &fs_err::tokio::read_to_string(&path).await?)?;
            ("load", host.into_iter().map(|host| host.app).collect(), json!({ "params": { "provider": { "type": "disk", "path": target } }, "breakOnStart": false }))
        }
    };
    let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await?;
    let served = listener.local_addr()?;
    let (notify, pending) = oneshot::channel();
    let tools = tools.clone();
    drop(tracker.spawn(spawned.track_future(async move {
        let mut opened = Some(notify);
        #[cfg(target_os = "macos")]
        let mut owned = None;
        let run = async {
            let (mut service, session) = answered(async {
                let (stream, boot) = cfg_select! {
                    target_os = "macos" => tools.connect(&mut owned).await?,
                    _ => tools.connect().await?,
                };
                let mut service = Service::connect(stream, wanted, boot).await?;
                let Loaded { plugin_session_id } = service.request(action, fields).await?;
                Ok((service, plugin_session_id))
            })
            .await?;
            let (running, session) = match answered(async {
                let Debugged { wsdebug_url } = service.request("debug", json!({ "pluginSessionId": session })).await?;
                let stream = TcpStream::connect(service.socket.get_ref().peer_addr()?).await?;
                client_async(wsdebug_url.replacen("ws=", "ws://", 1), stream).await.map(|(host, _)| host).map_err(UxpError::from)
            })
            .await
            {
                Err(error) => (Err(error), session),
                Ok(mut runtime_socket) => {
                    let reload = CancellationToken::new();
                    let (running, session) = {
                        let (enable, release) = (request("Debugger.enable", &json!({})), request("Runtime.runIfWaitingForDebugger", &json!({})));
                        let instrumented = request("Debugger.setInstrumentationBreakpoint", &json!({ "instrumentation": "beforeScriptWithSourceMapExecution" }));
                        let (start, reloading) = match entry {
                            Entry::Plugin => (vec![release, enable, instrumented], Some(&reload)),
                            Entry::Script { .. } => (vec![enable, release], None),
                        };
                        match answered(async { Ok(runtime_socket.send_all(&mut stream::iter(start).map(Ok)).await?) }).await {
                            Ok(()) if opened.take().is_some_and(|ready| ready.send(Ok(())).is_ok()) => {
                                let mut relaying = pin!(async {
                                    let debugger_socket = answered(async {
                                        let (stream, _) = listener.accept().await?;
                                        Ok(accept_async(stream).await?)
                                    })
                                    .await?;
                                    let ((host_sink, host_source), (debugger_sink, debugger_source)) = ((&mut runtime_socket).split::<Message>(), debugger_socket.split::<Message>());
                                    let ended = || stream::iter([Ok(None)]);
                                    let heard = stream::select(
                                        texts(host_source).map_ok(|message| Some(Either::Left(message))).chain(ended()),
                                        texts(debugger_source).map_ok(|message| Some(Either::Right(message))).chain(ended()),
                                    );
                                    let heard = tokio_stream::StreamExt::map_while(heard, Result::transpose);
                                    let held = Run::Held { events: Vec::new(), entered: false };
                                    heard
                                        .try_fold((held, host_sink, debugger_sink), async |(run, mut host, mut debugger), incoming| {
                                            let decoded = incoming.map(|raw| decode::<Inspected>("DevTools protocol message", &raw).map(|inspected| (raw, inspected))).factor_err()?;
                                            let run = match decoded {
                                                Either::Left((message, inspected)) => {
                                                    let paused_on_entry = matches!(inspected, Inspected { method: Method::Paused, params: Params { reason: Reason::Instrumentation }, .. });
                                                    match (run, inspected) {
                                                        (Run::Held { events, entered }, Inspected { id: Some(RELAY), .. }) => Run::Held { events, entered: entered || paused_on_entry },
                                                        (run @ (Run::Replaced | Run::Debugged), Inspected { id: Some(RELAY), .. })
                                                        | (run @ Run::Replaced, Inspected { method: Method::Resumed, .. }) => run,
                                                        (Run::Held { mut events, entered }, Inspected { method: Method::ScriptParsed | Method::Paused | Method::Resumed, .. }) => {
                                                            events.push(message);
                                                            Run::Held { events, entered: entered || paused_on_entry }
                                                        }
                                                        (Run::Replaced, Inspected { method: Method::Paused, .. }) => {
                                                            host.send(request("Debugger.resume", &json!({}))).await?;
                                                            Run::Replaced
                                                        }
                                                        (Run::Replaced, Inspected { method: Method::ExecutionContextDestroyed, .. }) => Run::Debugged,
                                                        (run @ (Run::Held { .. } | Run::Replaced | Run::Debugged), Inspected { .. }) => {
                                                            debugger.send(Message::Text(message)).await?;
                                                            run
                                                        }
                                                    }
                                                }
                                                Either::Right((_, Inspected { id, method: Method::RunIfWaitingForDebugger, .. })) => {
                                                    debugger.send(text(&json!({ "id": id, "result": {} }))).await?;
                                                    match (run, reloading) {
                                                        (Run::Held { entered: false, .. }, Some(restart)) => {
                                                            host.send(request("Debugger.resume", &json!({}))).await?;
                                                            restart.cancel();
                                                            Run::Replaced
                                                        }
                                                        (Run::Held { events, .. }, _) => {
                                                            debugger.send_all(&mut stream::iter(events).map(|event| Ok(Message::Text(event)))).await?;
                                                            Run::Debugged
                                                        }
                                                        (Run::Replaced | Run::Debugged, _) => Run::Debugged,
                                                    }
                                                }
                                                Either::Right((message, Inspected { .. })) => {
                                                    host.send(Message::Text(message)).await?;
                                                    run
                                                }
                                            };
                                            Ok((run, host, debugger))
                                        })
                                        .await
                                        .map(drop)
                                });
                                let drain = async |socket: &mut WebSocketStream<TcpStream>| frames(socket).try_for_each(|_| ready(Ok(()))).await;
                                match tokio::select! {
                                    ended = &mut relaying => Either::Left(ended),
                                    drained = reload.run_until_cancelled(drain(&mut service.socket)) => Either::Right(drained),
                                } {
                                    Either::Left(ended) | Either::Right(Some(ended)) => (ended, session),
                                    Either::Right(None) => {
                                        let (loaded, ended) = {
                                            let mut loading = pin!(answered(service.request::<Loaded>("reload", json!({ "pluginSessionId": session }))));
                                            tokio::select! {
                                                loaded = &mut loading => (loaded, None),
                                                ended = &mut relaying => (loading.await, Some(ended)),
                                            }
                                        };
                                        match (loaded, ended) {
                                            (Ok(Loaded { plugin_session_id }), Some(disconnected)) => (disconnected, plugin_session_id),
                                            (Ok(Loaded { plugin_session_id }), None) => (
                                                tokio::select! {
                                                    disconnected = &mut relaying => disconnected,
                                                    closed = drain(&mut service.socket) => closed,
                                                },
                                                plugin_session_id,
                                            ),
                                            (Err(error), ended) => (ended.and_then(Result::err).map_or(Err(error), Err), session),
                                        }
                                    }
                                }
                            }
                            ended => (ended, session),
                        }
                    };
                    OptionFuture::from((!runtime_socket.is_terminated()).then(|| {
                        answered(async move {
                            const DISABLE: i32 = RELAY - 1;
                            runtime_socket.send(text(&json!({ "id": DISABLE, "method": "Debugger.disable" }))).await?;
                            let answers = texts(&mut runtime_socket)
                                .try_filter_map(|message| ready(decode::<Inspected>("DevTools protocol message", &message).map(|answer| (answer.id == Some(DISABLE)).then_some(answer))));
                            let answer = pin!(answers).try_next().await?.ok_or(UxpError::Closed)?;
                            answer.error.map_or(Ok(()), |error| Err(UxpError::Disable { message: error.message }))?;
                            Ok(runtime_socket.close(None).await?)
                        })
                    }))
                    .await
                    .transpose()
                    .map_or_else(report, drop);
                    (running, session)
                }
            };
            match entry {
                Entry::Plugin => answered(service.request::<IgnoredAny>("unload", json!({ "pluginSessionId": session }))).await.map_or_else(report, drop),
                Entry::Script { .. } => (),
            }
            running
        }
        .await;
        #[cfg(target_os = "macos")]
        {
            let _exclusive = OptionFuture::from(owned.is_some().then(|| tools.launched.lock())).await;
            let app = owned.and_then(Arc::into_inner);
            let pid = app.as_ref().and_then(|app| u32::try_from(app.processIdentifier()).ok()).and_then(NonZero::new);
            match (app.map(|app| (app.terminate(), app)), pid) {
                (Some((true, _)), Some(pid)) => answered(async { Ok(rasm_process::exited(pid).await?) }).await.unwrap_or_else(report),
                (Some((_, app)), _) if !app.isTerminated() => {
                    tracing::warn!("UXP Developer Tools refused to quit")
                }
                (Some(_) | None, _) => {}
            }
        }
        match (run, opened) {
            (Err(error), Some(ready)) => ready.send(Err(error)).err().and_then(Result::err).into_iter().for_each(report),
            (Err(error), None) => report(error),
            (Ok(()), _) => (),
        }
    })));
    pending.await.map_err(|oneshot::error::RecvError { .. }| UxpError::Closed)??;
    Ok(served)
}
