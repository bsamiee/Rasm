use core::future::ready;
use core::iter;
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
use futures::future::{self, OptionFuture};
use futures::stream::FusedStream as _;
use futures::{SinkExt as _, Stream, StreamExt as _, TryStreamExt as _, stream};
use itertools::Itertools as _;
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

use crate::dap::decoded;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Boot {
    Running,
    Started,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Entry<'target> {
    Plugin,
    Script { app: &'static str, folder: &'target Utf8Path, name: &'target str },
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const RELAY: i32 = i32::MAX;
const DISABLE: i32 = RELAY - 1;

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
    DidRemoveRuntimeClient {
        id: u64,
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
    #[error("UXP session abandoned by its caller")]
    Abandoned,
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
        #[cfg(target_os = "macos")]
        let start = || {
            let workspace = NSWorkspace::sharedWorkspace();
            let url = workspace.URLForApplicationWithBundleIdentifier(&NSString::from_str(BUNDLE)).ok_or(UxpError::Uninstalled)?;
            let options = NSWorkspaceOpenConfiguration::configuration();
            options.setActivates(false);
            options.setCreatesNewApplicationInstance(true);
            let (notify, opened) = oneshot::channel();
            let notify = Mutex::new(Some(notify));
            #[expect(unsafe_code, reason = "NSWorkspace completion passes unowned Objective-C pointers")]
            let completed = RcBlock::new(move |application: *mut NSRunningApplication, failure: *mut NSError| {
                let (application, failure) = unsafe { (Retained::retain(application), Retained::retain(failure)) };
                let quit: fn(Retained<NSRunningApplication>) = |app| _ = app.terminate();
                let started = application.map(|app| DropGuard::new(app, quit)).ok_or(UxpError::Unstarted { source: failure });
                drop(notify.replace(None).map(|notify| notify.send(started)));
            });
            workspace.openApplicationAtURL_configuration_completionHandler(&url, &options, Some(&completed));
            Ok::<_, UxpError>(opened)
        };
        let written = match OptionFuture::from(self.preferences.as_ref().map(fs_err::tokio::read_to_string)).await.transpose() {
            Err(error) if error.kind() == io::ErrorKind::NotFound => None,
            read => read?,
        };
        let preferences = written.zip(self.preferences.as_ref()).map(|(text, path)| decode::<Preferences>(&path.display().to_string(), &text)).transpose()?;
        let address = SocketAddr::from((Ipv4Addr::LOCALHOST, preferences.and_then(|held| held.port).unwrap_or(PORT)));
        cfg_select! {
            target_os = "macos" => {
                let mut launched = self.launched.lock().await;
                *owned = launched.upgrade();
                match TcpStream::connect(address).await {
                    Err(error) if error.kind() == io::ErrorKind::ConnectionRefused => {
                        let launch = async {
                            let opened = start()?;
                            let app = Arc::new(DropGuard::dismiss(opened.await.map_err(|oneshot::error::RecvError { .. }| UxpError::Closed)??));
                            *launched = Arc::downgrade(&app);
                            *owned = Some(app);
                            Ok::<_, UxpError>(())
                        };
                        let absent = NSRunningApplication::runningApplicationsWithBundleIdentifier(&NSString::from_str(BUNDLE)).is_empty();
                        OptionFuture::from(absent.then_some(launch)).await.transpose()?;
                        let attempts = IntervalStream::new(time::interval(Duration::from_millis(100))).then(|_| TcpStream::connect(address));
                        let listening = attempts.filter(|attempt| ready(!matches!(attempt, Err(failure) if failure.kind() == io::ErrorKind::ConnectionRefused)));
                        Ok((pin!(listening).next().await.ok_or(UxpError::Closed)??, Boot::Started))
                    }
                    stream => Ok((stream?, if owned.is_some() { Boot::Started } else { Boot::Running })),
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
    async fn connect(stream: TcpStream, wanted: &[String], boot: Boot) -> Result<Self, UxpError> {
        let address = stream.peer_addr()?;
        let (mut socket, _) = client_async(format!("ws://{address}/socket/cli"), stream).await?;
        let mut clients = Vec::new();
        let added = |frame| match frame {
            Frame::DidAddRuntimeClient { id, app } => {
                clients.push((id, app.app_id));
                ready(Ok(None))
            }
            Frame::DidRemoveRuntimeClient { id } => {
                clients.retain(|(client, _)| *client != id);
                ready(Ok(None))
            }
            Frame::DidCompleteConnection => ready(Ok(Some(()))),
            Frame::Reply { .. } | Frame::Other => ready(Ok(None)),
        };
        frames(&mut socket).try_filter_map(added).try_next().await?.ok_or(UxpError::Closed)?;
        let client = match (clients.iter().find(|(_, app)| wanted.contains(app)), boot) {
            (Some((id, _)), _) => Ok(*id),
            (None, Boot::Running) => Err(UxpError::Host { wanted: wanted.to_vec(), connected: clients.into_iter().map(|(_, app)| app).collect() }),
            (None, Boot::Started) => frames(&mut socket)
                .try_filter_map(|frame| {
                    ready(Ok(match frame {
                        Frame::DidAddRuntimeClient { id, app } if wanted.contains(&app.app_id) => Some(id),
                        Frame::DidAddRuntimeClient { .. } | Frame::DidRemoveRuntimeClient { .. } | Frame::DidCompleteConnection | Frame::Reply { .. } | Frame::Other => None,
                    }))
                })
                .try_next()
                .await?
                .ok_or(UxpError::Closed),
        }?;
        Ok(Self { socket, client, requests: 0 })
    }

    async fn request<T>(&mut self, action: &'static str, fields: Value) -> Result<T, UxpError>
    where T: DeserializeOwned {
        self.requests = self.requests.strict_add(1);
        let asked = self.requests;
        self.socket.send(text(&json!({ "command": "proxy", "clientId": self.client, "requestId": asked, "message": Plugin { action, fields } }))).await?;
        let replied = frames(&mut self.socket)
            .try_filter_map(|frame| {
                ready(Ok(match frame {
                    Frame::Reply { request_id, error, answer } if request_id == asked => Some((error, answer)),
                    Frame::DidAddRuntimeClient { .. } | Frame::DidRemoveRuntimeClient { .. } | Frame::DidCompleteConnection | Frame::Reply { .. } | Frame::Other => None,
                }))
            })
            .try_next()
            .await?;
        let (error, answer) = replied.ok_or(UxpError::Closed)?;
        error.is_empty().ok_or_else(|| UxpError::Refused { action, error })?;
        serde_path_to_error::deserialize(Value::Object(answer)).map_err(|source| UxpError::Decoded { subject: action.to_owned(), source })
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn text(message: &Value) -> Message { Message::text(message.to_string()) }

fn command(method: &str, params: &Value) -> Message { text(&json!({ "id": RELAY, "method": method, "params": params })) }

async fn answered<T>(waiting: impl Future<Output = Result<T, UxpError>>) -> Result<T, UxpError> {
    const ANSWERED: Duration = Duration::from_secs(20);
    time::timeout(ANSWERED, waiting).await.map_err(|source| UxpError::Unanswered { limit: ANSWERED, source })?
}

fn report(error: UxpError) {
    tracing::warn!({ EXCEPTION_MESSAGE } = %Report::new(error), "UXP session ended with a failure");
}

fn decode<T>(subject: &str, text: &str) -> Result<T, UxpError>
where T: DeserializeOwned {
    decoded(text.as_bytes()).map_err(|source| UxpError::Decoded { subject: subject.to_owned(), source })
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

pub(crate) fn script_host(target: &Utf8Path) -> Entry<'_> {
    let app = match target.extension() {
        Some("idjs") => Some("ID"),
        Some("psjs") => Some("PS"),
        Some(_) | None => None,
    };
    let script = app.zip(target.parent()).zip(target.file_name()).map(|((app, folder), name)| Entry::Script { app, folder, name });
    script.unwrap_or(Entry::Plugin)
}

pub(crate) async fn attach(target: Utf8PathBuf, tools: DeveloperTools, opened: oneshot::Sender<Result<SocketAddr, UxpError>>) {
    let entry = script_host(&target);
    let reload = CancellationToken::new();
    #[cfg(target_os = "macos")]
    let mut owned = None;
    let (mut loaded, mut inspector, mut waiting) = (None, None, Some(opened));
    let drain = async |socket: &mut WebSocketStream<TcpStream>| frames(socket).try_for_each(|_| ready(Ok(()))).await;
    let resume = || command("Debugger.resume", &json!({}));
    let answer = |id: Option<i32>| text(&json!({ "id": id, "result": {} }));
    let relay = async |run: Run, from_host: bool, message: Utf8Bytes, reloads: bool, runtime: &mut WebSocketStream<TcpStream>, debugger: &mut WebSocketStream<TcpStream>| {
        let inspected = decode("DevTools protocol message", &message)?;
        let next = match (run, from_host, inspected) {
            (run @ (Run::Held { .. } | Run::Replaced | Run::Debugged), true, Inspected { id: Some(RELAY), .. }) | (run @ Run::Replaced, true, Inspected { method: Method::Resumed, .. }) => run,
            (Run::Held { mut events, entered }, true, Inspected { method: method @ (Method::ScriptParsed | Method::Paused | Method::Resumed), params: Params { reason }, .. }) => {
                events.push(message);
                Run::Held { events, entered: entered || matches!((method, reason), (Method::Paused, Reason::Instrumentation)) }
            }
            (Run::Replaced, true, Inspected { method: Method::Paused, .. }) => {
                runtime.send(resume()).await?;
                Run::Replaced
            }
            (Run::Replaced, true, Inspected { method: Method::ExecutionContextDestroyed, .. }) => Run::Debugged,
            (Run::Held { entered: false, .. }, false, Inspected { id, method: Method::RunIfWaitingForDebugger, .. }) if reloads => {
                let (acknowledged, resumed) = future::join(debugger.send(answer(id)), runtime.send(resume())).await;
                acknowledged.and(resumed)?;
                reload.cancel();
                Run::Replaced
            }
            (Run::Held { events, .. }, false, Inspected { id, method: Method::RunIfWaitingForDebugger, .. }) => {
                debugger.send_all(&mut stream::iter(iter::chain([answer(id)], events.into_iter().map(Message::Text)).map(Ok))).await?;
                Run::Debugged
            }
            (Run::Replaced | Run::Debugged, false, Inspected { id, method: Method::RunIfWaitingForDebugger, .. }) => {
                debugger.send(answer(id)).await?;
                Run::Debugged
            }
            (
                run @ (Run::Held { .. } | Run::Replaced | Run::Debugged),
                direction,
                Inspected { method: Method::RunIfWaitingForDebugger | Method::ExecutionContextDestroyed | Method::ScriptParsed | Method::Paused | Method::Resumed | Method::Other, .. },
            ) => {
                let destination = if direction { debugger } else { runtime };
                destination.send(Message::Text(message)).await?;
                run
            }
        };
        Ok::<_, UxpError>(next)
    };
    let run = async {
        let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await?;
        let (enable, release) = (command("Debugger.enable", &json!({})), command("Runtime.runIfWaitingForDebugger", &json!({})));
        let (action, wanted, fields, start, reloads) = match &entry {
            Entry::Script { app, folder, name } =>
                ("runScript", vec![(*app).to_owned()], json!({ "params": { "provider": { "type": "disk", "path": folder }, "fileName": name, "userArgs": [] } }), vec![enable, release], false),
            Entry::Plugin => {
                let path = target.join("manifest.json");
                let Manifest { host } = decode(path.as_str(), &fs_err::tokio::read_to_string(&path).await?)?;
                let instrumented = command("Debugger.setInstrumentationBreakpoint", &json!({ "instrumentation": "beforeScriptWithSourceMapExecution" }));
                let fields = json!({ "params": { "provider": { "type": "disk", "path": target } }, "breakOnStart": false });
                ("load", host.into_iter().map(|host| host.app).collect(), fields, vec![release, enable, instrumented], true)
            }
        };
        let (service, session) = loaded.insert(
            answered(async {
                let (stream, boot) = cfg_select! {
                    target_os = "macos" => tools.connect(&mut owned).await?,
                    _ => tools.connect().await?,
                };
                let mut service = Service::connect(stream, &wanted, boot).await?;
                let Loaded { plugin_session_id } = service.request(action, fields).await?;
                Ok((service, plugin_session_id))
            })
            .await?,
        );
        let runtime = inspector.insert(
            answered(async {
                let Debugged { wsdebug_url } = service.request("debug", json!({ "pluginSessionId": session })).await?;
                let stream = TcpStream::connect(service.socket.get_ref().peer_addr()?).await?;
                Ok(client_async(wsdebug_url.replacen("ws=", "ws://", 1), stream).await?.0)
            })
            .await?,
        );
        answered(async { Ok(runtime.send_all(&mut stream::iter(start).map(Ok)).await?) }).await?;
        let served = listener.local_addr()?;
        waiting.take().is_some_and(|sender| sender.send(Ok(served)).is_ok()).ok_or(UxpError::Abandoned)?;
        let mut debugger = tokio::select! {
            accepted = answered(async { Ok(accept_async(listener.accept().await?.0).await?) }) => accepted,
            drained = drain(&mut service.socket) => drained.and(Err(UxpError::Closed)),
        }?;
        let initial = Run::Held { events: Vec::new(), entered: false };
        let relaying = stream::try_unfold((initial, runtime, &mut debugger), async |(state, host, client)| {
            let (from_host, frame) = tokio::select! {
                frame = host.next() => (true, frame.transpose()?),
                frame = client.next() => (false, frame.transpose()?),
            };
            let next = match frame {
                Some(Message::Text(message)) => Some(relay(state, from_host, message, reloads, host, client).await?),
                Some(_) => Some(state),
                None => None,
            };
            Ok::<_, UxpError>(next.map(|updated| ((), (updated, host, client))))
        });
        let mut relaying = pin!(relaying.try_for_each(|()| ready(Ok(()))));
        let interrupted = tokio::select! {
            ended = &mut relaying => Some(ended),
            drained = reload.run_until_cancelled(drain(&mut service.socket)) => drained,
        };
        match interrupted {
            Some(ended) => ended,
            None => {
                let (replacement, ended) = {
                    let mut reloading = pin!(answered(service.request::<Loaded>("reload", json!({ "pluginSessionId": session }))));
                    tokio::select! {
                        result = &mut reloading => (result, None),
                        ended = &mut relaying => (reloading.await, Some(ended)),
                    }
                };
                let replaced = replacement.map(|Loaded { plugin_session_id }| *session = plugin_session_id);
                let ended = ended.transpose()?;
                replaced?;
                match ended {
                    Some(()) => Ok(()),
                    None => tokio::select! {
                        disconnected = &mut relaying => disconnected,
                        closed = drain(&mut service.socket) => closed,
                    },
                }
            }
        }
    }
    .await;
    let disabled = OptionFuture::from(inspector.as_mut().filter(|runtime| !runtime.is_terminated()).map(|runtime| {
        answered(async move {
            runtime.send(text(&json!({ "id": DISABLE, "method": "Debugger.disable" }))).await?;
            let disabling = texts(&mut *runtime)
                .and_then(|raw| ready(decode::<Inspected>("DevTools protocol message", &raw)))
                .try_filter(|reply| ready(reply.id == Some(DISABLE)))
                .try_next()
                .await?
                .ok_or(UxpError::Closed)?;
            disabling.error.map_or(Ok(()), |error| Err(UxpError::Disable { message: error.message }))?;
            Ok(runtime.close(None).await?)
        })
    }))
    .await;
    let unloading = loaded.as_mut().filter(|_| entry == Entry::Plugin);
    let unloaded = OptionFuture::from(unloading.map(|(service, session)| answered(service.request::<IgnoredAny>("unload", json!({ "pluginSessionId": session }))))).await;
    iter::chain(disabled, unloaded.map(|outcome| outcome.map(drop))).filter_map(Result::err).for_each(report);
    #[cfg(target_os = "macos")]
    {
        let _exclusive = OptionFuture::from(owned.is_some().then(|| tools.launched.lock())).await;
        let app = owned.and_then(Arc::into_inner);
        let pid = app.as_ref().and_then(|app| u32::try_from(app.processIdentifier()).ok()).and_then(NonZero::new);
        match (app.map(|app| (app.terminate(), app)), pid) {
            (Some((true, _)), Some(pid)) => answered(async { Ok(rasm_cli::process::exited(pid).await?) }).await.unwrap_or_else(report),
            (Some((_, app)), _) if !app.isTerminated() => tracing::warn!("UXP Developer Tools refused to quit"),
            (Some(_) | None, _) => (),
        }
    }
    match (run, waiting) {
        (Err(error), Some(sender)) => sender.send(Err(error)).err().and_then(Result::err).into_iter().for_each(report),
        (Err(error), None) => report(error),
        (Ok(()), _) => (),
    }
}
