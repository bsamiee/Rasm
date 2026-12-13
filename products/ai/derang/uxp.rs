use core::future::ready;
use core::iter;
#[cfg(target_os = "macos")]
use core::mem::DropGuard;
use core::net::{Ipv4Addr, SocketAddr};
#[cfg(target_os = "macos")]
use core::num::NonZero;
use core::ops::ControlFlow;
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
    Held(Vec<Utf8Bytes>),
    Replaced,
    Debugged,
}

#[derive(Debug, Default)]
struct Connecting {
    confirmed: bool,
    selected: Option<u64>,
    connected: Vec<String>,
}

impl Connecting {
    fn heard(self, frame: Option<Frame>, wanted: &[String], boot: Boot) -> ControlFlow<Result<u64, Vec<String>>, Self> {
        match frame {
            Some(Frame::DidAddRuntimeClient { id, app }) if wanted.contains(&app.app_id) =>
                if self.confirmed {
                    ControlFlow::Break(Ok(id))
                } else {
                    ControlFlow::Continue(Self { selected: self.selected.or(Some(id)), ..self })
                },
            Some(Frame::DidAddRuntimeClient { app, .. }) => ControlFlow::Continue(Self { connected: iter::chain(self.connected, [app.app_id]).collect(), ..self }),
            Some(Frame::DidCompleteConnection) => match (self.selected, boot) {
                (Some(id), Boot::Running | Boot::Started) => ControlFlow::Break(Ok(id)),
                (None, Boot::Running) => ControlFlow::Break(Err(self.connected)),
                (None, Boot::Started) => ControlFlow::Continue(Self { confirmed: true, ..self }),
            },
            Some(Frame::Reply { .. } | Frame::Other) => ControlFlow::Continue(self),
            None => ControlFlow::Break(Err(self.connected)),
        }
    }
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
                            NSRunningApplication::runningApplicationsWithBundleIdentifier(&bundle).is_empty().then(|| Self::launch(&bundle)).transpose()?
                        };
                        OptionFuture::from(starting).await.transpose()?.map(Arc::new).into_iter().for_each(|app| {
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

    #[cfg(target_os = "macos")]
    #[expect(unsafe_code, reason = "NSWorkspace openApplication completion block hands back raw Objective-C pointers requiring Retained::retain")]
    fn launch(bundle: &NSString) -> Result<impl Future<Output = Result<Retained<NSRunningApplication>, UxpError>> + use<>, UxpError> {
        let workspace = NSWorkspace::sharedWorkspace();
        let url = workspace.URLForApplicationWithBundleIdentifier(bundle).ok_or(UxpError::Uninstalled)?;
        let options = NSWorkspaceOpenConfiguration::configuration();
        options.setActivates(false);
        options.setCreatesNewApplicationInstance(true);
        let (notify, opened) = oneshot::channel();
        let notify = Mutex::new(Some(notify));
        let completed = RcBlock::new(move |application: *mut NSRunningApplication, error: *mut NSError| {
            let retained = unsafe { Retained::retain(application) }.map(|app| {
                DropGuard::new(app, |app: Retained<NSRunningApplication>| {
                    app.terminate();
                })
            });
            let result = retained.ok_or_else(|| UxpError::Unstarted { source: unsafe { Retained::retain(error) } });
            drop(notify.replace(None).map(|notify| notify.send(result)));
        });
        workspace.openApplicationAtURL_configuration_completionHandler(&url, &options, Some(&completed));
        Ok(async move { opened.await.map_err(|oneshot::error::RecvError { .. }| UxpError::Closed)?.map(DropGuard::dismiss) })
    }

    #[cfg(target_os = "macos")]
    async fn close(&self, owned: Option<Arc<Retained<NSRunningApplication>>>) {
        let _exclusive = OptionFuture::from(owned.is_some().then(|| self.launched.lock())).await;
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
}

struct Service {
    socket: WebSocketStream<TcpStream>,
    client: u64,
    requests: u64,
}

impl Service {
    async fn connect(stream: TcpStream, wanted: Vec<String>, boot: Boot) -> Result<Self, UxpError> {
        let address = stream.peer_addr()?;
        let (mut socket, _) = client_async(format!("ws://{address}/socket/cli"), stream).await?;
        let steps = stream::unfold(Some((frames(&mut socket), Connecting::default())), async |state| {
            let (mut messages, held) = state?;
            Some(match messages.try_next().await.map(|frame| held.heard(frame, &wanted, boot)) {
                Ok(ControlFlow::Continue(held)) => (Ok(None), Some((messages, held))),
                Ok(ControlFlow::Break(decided)) => (Ok(Some(decided)), None),
                Err(error) => (Err(error), None),
            })
        });
        let decided = pin!(steps.try_filter_map(|decided| ready(Ok(decided)))).try_next().await?.ok_or(UxpError::Closed)?;
        Ok(Self { socket, client: decided.map_err(|connected| UxpError::Host { wanted, connected })?, requests: 0 })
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

fn request(method: &str, params: &Value) -> Message { text(&json!({ "id": RELAY, "method": method, "params": params })) }

pub(crate) async fn attach(target: &Utf8Path, tracker: &TaskTracker, spawned: &TaskTracker, tools: &DeveloperTools) -> Result<SocketAddr, UxpError> {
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
            let (mut service, mut session) = answered(async {
                let (stream, boot) = cfg_select! {
                    target_os = "macos" => tools.connect(&mut owned).await?,
                    _ => tools.connect().await?,
                };
                let mut service = Service::connect(stream, wanted, boot).await?;
                let Loaded { plugin_session_id } = service.request(action, fields).await?;
                Ok((service, plugin_session_id))
            })
            .await?;
            let mut runtime_socket = answered(service.inspect(&session)).await?;
            let reload = CancellationToken::new();
            let running = async {
                let (enable, release) = (request("Debugger.enable", &json!({})), request("Runtime.runIfWaitingForDebugger", &json!({})));
                let instrumented = request("Debugger.setInstrumentationBreakpoint", &json!({ "instrumentation": "beforeScriptWithSourceMapExecution" }));
                let (start, reloading) = match entry {
                    Entry::Plugin => (vec![release, enable, instrumented], Some(&reload)),
                    Entry::Script { .. } => (vec![enable, release], None),
                };
                answered(async { Ok(runtime_socket.send_all(&mut stream::iter(start).map(Ok)).await?) }).await?;
                if opened.take().is_some_and(|ready| ready.send(Ok(())).is_ok()) {
                    let serving = async {
                        let drained = reload.run_until_cancelled(frames(&mut service.socket).try_for_each(|_| ready(Ok(())))).await.transpose()?;
                        OptionFuture::from(drained.is_none().then(|| async {
                            let Loaded { plugin_session_id } = answered(service.request("reload", json!({ "pluginSessionId": session.as_str() }))).await?;
                            session = plugin_session_id;
                            frames(&mut service.socket).try_for_each(|_| ready(Ok(()))).await
                        }))
                        .await
                        .transpose()
                        .map(drop)
                    };
                    let relaying = async {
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
                        let heard = heard.try_take_while(|message| ready(Ok(message.is_some()))).try_filter_map(|message| ready(Ok(message)));
                        let relayed = heard.try_fold((Run::Held(Vec::new()), false, host_sink, debugger_sink), async |(run, entered, mut host, mut debugger), message| {
                            let inspected: Inspected = decode(
                                "DevTools protocol message",
                                match &message {
                                    Either::Left(body) | Either::Right(body) => body,
                                },
                            )?;
                            match (message, inspected) {
                                (Either::Left(message), inspected) => {
                                    let entered = entered || matches!(inspected, Inspected { method: Method::Paused, params: Params { reason: Reason::Instrumentation }, .. });
                                    let run = match (run, inspected) {
                                        (run @ (Run::Held(_) | Run::Replaced | Run::Debugged), Inspected { id: Some(RELAY), .. })
                                        | (run @ Run::Replaced, Inspected { method: Method::Resumed, .. }) => run,
                                        (Run::Held(mut events), Inspected { method: Method::ScriptParsed | Method::Paused | Method::Resumed, .. }) => {
                                            events.push(message);
                                            Run::Held(events)
                                        }
                                        (Run::Replaced, Inspected { method: Method::Paused, .. }) => {
                                            host.send(request("Debugger.resume", &json!({}))).await?;
                                            Run::Replaced
                                        }
                                        (Run::Replaced, Inspected { method: Method::ExecutionContextDestroyed, .. }) => Run::Debugged,
                                        (run @ (Run::Held(_) | Run::Replaced | Run::Debugged), Inspected { .. }) => {
                                            debugger.send(Message::Text(message)).await?;
                                            run
                                        }
                                    };
                                    Ok((run, entered, host, debugger))
                                }
                                (Either::Right(_), Inspected { id, method: Method::RunIfWaitingForDebugger, .. }) => {
                                    debugger.send(text(&json!({ "id": id, "result": {} }))).await?;
                                    let run = match (run, reloading.filter(|_| !entered)) {
                                        (Run::Held(_), Some(restart)) => {
                                            host.send(request("Debugger.resume", &json!({}))).await?;
                                            restart.cancel();
                                            Run::Replaced
                                        }
                                        (Run::Held(events), None) => {
                                            debugger.send_all(&mut stream::iter(events).map(|event| Ok(Message::Text(event)))).await?;
                                            Run::Debugged
                                        }
                                        (Run::Replaced | Run::Debugged, _) => Run::Debugged,
                                    };
                                    Ok((run, entered, host, debugger))
                                }
                                (Either::Right(message), Inspected { .. }) => {
                                    host.send(Message::Text(message)).await?;
                                    Ok((run, entered, host, debugger))
                                }
                            }
                        });
                        relayed.await.map(drop)
                    };
                    tokio::select! {
                        ended = relaying => ended,
                        closed = serving => closed,
                    }
                } else {
                    Ok(())
                }
            }
            .await;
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
            match entry {
                Entry::Plugin => answered(service.request::<IgnoredAny>("unload", json!({ "pluginSessionId": session }))).await.map_or_else(report, drop),
                Entry::Script { .. } => (),
            }
            running
        }
        .await;
        #[cfg(target_os = "macos")]
        tools.close(owned).await;
        match (run, opened) {
            (Err(error), Some(ready)) => ready.send(Err(error)).err().and_then(Result::err).into_iter().for_each(report),
            (Err(error), None) => report(error),
            (Ok(()), _) => (),
        }
    })));
    pending.await.map_err(|oneshot::error::RecvError { .. }| UxpError::Closed)??;
    Ok(served)
}
