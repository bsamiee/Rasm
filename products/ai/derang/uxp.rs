use core::future::ready;
use core::mem;
#[cfg(target_os = "macos")]
use core::mem::DropGuard;
use core::net::{Ipv4Addr, SocketAddr};
#[cfg(target_os = "macos")]
use core::num::NonZero;
use core::time::Duration;
use std::error::Report;
use std::io;
use std::path::PathBuf;
#[cfg(target_os = "macos")]
use std::sync::{Arc, Weak, nonpoison::Mutex};

#[cfg(target_os = "macos")]
use block2::RcBlock;
use camino::Utf8Path;
use futures::future::OptionFuture;
use futures::stream::FusedStream as _;
use futures::{SinkExt as _, Stream, StreamExt as _, TryStreamExt as _, stream};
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
    #[error("hosts {} unconnected, connected {}", wanted.join(", "), connected.join(", "))]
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

    async fn connect(&self, #[cfg(target_os = "macos")] owned: &mut Option<Arc<Retained<NSRunningApplication>>>) -> Result<(TcpStream, bool), UxpError> {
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
                    Ok(stream) => return Ok((stream, owned.is_some())),
                    Err(error) if error.kind() == io::ErrorKind::ConnectionRefused => {}
                    Err(error) => return Err(error.into()),
                }
                let starting = {
                    let bundle = NSString::from_str(BUNDLE);
                    NSRunningApplication::runningApplicationsWithBundleIdentifier(&bundle).is_empty().then(|| Self::launch(&bundle)).transpose()?
                };
                if let Some(starting) = starting {
                    let app = Arc::new(starting.await?);
                    *launched = Arc::downgrade(&app);
                    *owned = Some(app);
                }
                let mut ready = time::interval(Duration::from_millis(100));
                loop {
                    ready.tick().await;
                    match TcpStream::connect(address).await {
                        Err(error) if error.kind() == io::ErrorKind::ConnectionRefused => {}
                        connected => return Ok((connected?, true)),
                    }
                }
            }
            _ => Ok((TcpStream::connect(address).await?, false)),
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
        let terminate = |app: Retained<NSRunningApplication>| {
            app.terminate();
        };
        let completed = RcBlock::new(move |application: *mut NSRunningApplication, error: *mut NSError| {
            let result = unsafe { Retained::retain(application) }.map(|app| DropGuard::new(app, terminate)).ok_or_else(|| UxpError::Unstarted { source: unsafe { Retained::retain(error) } });
            let notify = notify.lock().take();
            if let Some(notify) = notify {
                drop(notify.send(result));
            }
        });
        workspace.openApplicationAtURL_configuration_completionHandler(&url, &options, Some(&completed));
        Ok(async move { opened.await.map_err(|oneshot::error::RecvError { .. }| UxpError::Closed)?.map(DropGuard::dismiss) })
    }

    #[cfg(target_os = "macos")]
    async fn close(&self, owned: Option<Arc<Retained<NSRunningApplication>>>) {
        let Some(owned) = owned else { return };
        let _exclusive = self.launched.lock().await;
        let Some(app) = Arc::into_inner(owned) else { return };
        let pid = u32::try_from(app.processIdentifier()).ok().and_then(NonZero::new);
        if app.terminate()
            && let Some(pid) = pid
        {
            if let Err(error) = answered(async { Ok(rasm_process::exited(pid).await?) }).await {
                report(error);
            }
        } else if !app.isTerminated() {
            tracing::warn!("UXP Developer Tools refused to quit");
        }
    }
}

struct Service {
    socket: WebSocketStream<TcpStream>,
    client: u64,
    requests: u64,
}

impl Service {
    async fn connect(stream: TcpStream, wanted: Vec<String>, started: bool) -> Result<Self, UxpError> {
        let address = stream.peer_addr()?;
        let (mut socket, _) = client_async(format!("ws://{address}/socket/cli"), stream).await?;
        let (mut confirmed, mut selected, mut connected) = (false, None, Vec::new());
        let mut messages = frames(&mut socket);
        let client = loop {
            match messages.try_next().await? {
                Some(Frame::DidAddRuntimeClient { id, app }) if wanted.contains(&app.app_id) && confirmed => break Some(id),
                Some(Frame::DidAddRuntimeClient { id, app }) if wanted.contains(&app.app_id) => {
                    selected.get_or_insert(id);
                }
                Some(Frame::DidAddRuntimeClient { app, .. }) => connected.push(app.app_id),
                Some(Frame::DidCompleteConnection) if selected.is_some() || !started => break selected,
                Some(Frame::DidCompleteConnection) => confirmed = true,
                Some(Frame::Reply { .. } | Frame::Other) => {}
                None => break None,
            }
        };
        drop(messages);
        Ok(Self { socket, client: client.ok_or_else(|| UxpError::Host { wanted, connected })?, requests: 0 })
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
    let mut entered = false;
    let mut run = Run::Held(Vec::new());
    loop {
        tokio::select! {
            answered = async { texts(host).try_next().await } => {
                let Some(message) = answered? else { return Ok(()) };
                let inspected = inspect(&message)?;
                entered |= matches!(inspected, Inspected { method: Method::Paused, params: Params { reason: Reason::Instrumentation }, .. });
                match (&mut run, inspected) {
                    (Run::Held(_) | Run::Replaced | Run::Debugged, Inspected { id: Some(RELAY), .. }) | (Run::Replaced, Inspected { method: Method::Resumed, .. }) => {}
                    (Run::Held(events), Inspected { method: Method::ScriptParsed | Method::Paused | Method::Resumed, .. }) => events.push(message),
                    (Run::Replaced, Inspected { method: Method::Paused, .. }) => host.send(request("Debugger.resume", &json!({}))).await?,
                    (Run::Replaced, Inspected { method: Method::ExecutionContextDestroyed, .. }) => run = Run::Debugged,
                    (Run::Held(_) | Run::Replaced | Run::Debugged, Inspected { .. }) => debugger.send(Message::Text(message)).await?,
                }
            }
            asked = async { texts(&mut debugger).try_next().await } => {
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

async fn serve(service: &mut Service, session: &mut String, listener: TcpListener, loaded: bool, opened: &mut Option<oneshot::Sender<Result<(), UxpError>>>) -> Result<(), UxpError> {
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
            let Loaded { plugin_session_id } = answered(service.request("reload", json!({ "pluginSessionId": session.as_str() }))).await?;
            *session = plugin_session_id;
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
            const DISABLE: i32 = RELAY - 1;
            host.send(text(&json!({ "id": DISABLE, "method": "Debugger.disable" }))).await?;
            let mut messages =
                texts(&mut host).try_filter_map(|message| ready(decode::<Inspected>("DevTools protocol message", &message).map(|answer| (answer.id == Some(DISABLE)).then_some(answer))));
            let answer = messages.try_next().await?.ok_or(UxpError::Closed)?;
            drop(messages);
            if let Some(error) = answer.error {
                return Err(UxpError::Disable { message: error.message });
            }
            Ok(host.close(None).await?)
        })
        .await;
        if let Err(error) = released {
            report(error);
        }
    }
    running
}

pub(crate) async fn attach(target: &Utf8Path, tracker: &TaskTracker, spawned: &TaskTracker, tools: &DeveloperTools) -> Result<SocketAddr, UxpError> {
    let script = script_host(target);
    let loaded = script.is_none();
    let (action, wanted, fields) = if let Some((app, folder, name)) = script {
        ("runScript", vec![app.to_owned()], json!({ "params": { "provider": { "type": "disk", "path": folder }, "fileName": name, "userArgs": [] } }))
    } else {
        let path = target.join("manifest.json");
        let Manifest { host } = decode(path.as_str(), &fs_err::tokio::read_to_string(&path).await?)?;
        ("load", host.into_iter().map(|host| host.app).collect(), json!({ "params": { "provider": { "type": "disk", "path": target } }, "breakOnStart": false }))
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
                let (stream, booting) = cfg_select! {
                    target_os = "macos" => tools.connect(&mut owned).await?,
                    _ => tools.connect().await?,
                };
                let mut service = Service::connect(stream, wanted, booting).await?;
                let Loaded { plugin_session_id } = service.request(action, fields).await?;
                Ok((service, plugin_session_id))
            })
            .await?;
            let relayed = serve(&mut service, &mut session, listener, loaded, &mut opened).await;
            if loaded {
                answered(service.request::<IgnoredAny>("unload", json!({ "pluginSessionId": session }))).await.map_or_else(report, drop);
            }
            relayed
        }
        .await;
        #[cfg(target_os = "macos")]
        tools.close(owned).await;
        if let Err(error) = run {
            match opened {
                Some(ready) =>
                    if let Err(Err(error)) = ready.send(Err(error)) {
                        report(error);
                    },
                None => report(error),
            }
        }
    })));
    pending.await.map_err(|oneshot::error::RecvError { .. }| UxpError::Closed)??;
    Ok(served)
}
