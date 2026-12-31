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
#[cfg(target_os = "macos")]
use futures::StreamExt as _;
use futures::future::OptionFuture;
use futures::stream::FusedStream as _;
use futures::{SinkExt as _, Stream, TryStreamExt as _};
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

// --- [MODULES] -------------------------------------------------------------------------

mod inspector;

// --- [TYPES] ---------------------------------------------------------------------------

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
    #[error("UXP runtime client {id} disconnected")]
    Disconnected { id: u64 },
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

// --- [HOST]

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Entry<'target> {
    Plugin,
    Script { app: &'static str, folder: &'target Utf8Path, name: &'target str },
}

#[derive(Debug, Deserialize)]
struct Host {
    app: String,
}

#[serde_as]
#[derive(Debug, Deserialize)]
struct Manifest {
    #[serde_as(as = "OneOrMany<_>")]
    host: Vec<Host>,
}

#[serde_as]
#[derive(Debug, Deserialize)]
struct Preferences {
    #[serde_as(as = "Option<PickFirst<(_, DisplayFromStr)>>")]
    #[serde(default)]
    port: Option<u16>,
}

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
                        Ok((pin!(listening).next().await.ok_or(UxpError::Closed)??, true))
                    }
                    stream => Ok((stream?, owned.is_some())),
                }
            }
            _ => Ok((TcpStream::connect(address).await?, false)),
        }
    }
}

// --- [PROTOCOL]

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
struct Plugin<F> {
    action: &'static str,
    #[serde(flatten)]
    fields: F,
}

#[derive(Debug, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
struct Loaded {
    plugin_session_id: String,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Debugged {
    wsdebug_url: String,
}

struct Service {
    socket: WebSocketStream<TcpStream>,
    client: u64,
    requests: u64,
}

impl Service {
    async fn connect(stream: TcpStream, wanted: &[String], starting: bool) -> Result<Self, UxpError> {
        let address = stream.peer_addr()?;
        let (mut socket, _) = client_async(format!("ws://{address}/socket/cli"), stream).await?;
        let initial_client = |clients: Vec<(u64, String)>| match clients.iter().find(|(_, app)| wanted.contains(app)) {
            Some((id, _)) => Ok(Some(*id)),
            None if starting => Ok(None),
            None => Err(UxpError::Host { wanted: wanted.to_vec(), connected: clients.into_iter().map(|(_, app)| app).collect() }),
        };
        let mut initial = Some(Vec::new());
        let select = |frame| {
            ready(match (frame, &mut initial) {
                (Frame::DidAddRuntimeClient { id, app }, Some(clients)) => {
                    clients.push((id, app.app_id));
                    Ok(None)
                }
                (Frame::DidAddRuntimeClient { id, app }, None) => Ok(wanted.contains(&app.app_id).then_some(id)),
                (Frame::DidRemoveRuntimeClient { id }, Some(clients)) => {
                    clients.retain(|(client, _)| *client != id);
                    Ok(None)
                }
                (Frame::DidCompleteConnection, pending) => pending.take().map_or(Ok(None), initial_client),
                (Frame::DidRemoveRuntimeClient { .. }, None) | (Frame::Reply { .. } | Frame::Other, _) => Ok(None),
            })
        };
        let client = frames(&mut socket).try_filter_map(select).try_next().await?.ok_or(UxpError::Closed)?;
        Ok(Self { socket, client, requests: 0 })
    }

    async fn request<T>(&mut self, action: &'static str, fields: impl Serialize) -> Result<T, UxpError>
    where T: DeserializeOwned {
        self.requests = self.requests.strict_add(1);
        self.socket.send(text(&json!({ "command": "proxy", "clientId": self.client, "requestId": self.requests, "message": Plugin { action, fields } }))).await?;
        let (error, answer) = self.replies().try_next().await?.ok_or(UxpError::Closed)?;
        error.is_empty().ok_or_else(|| UxpError::Refused { action, error })?;
        serde_path_to_error::deserialize(Value::Object(answer)).map_err(|source| UxpError::Decoded { subject: action.to_owned(), source })
    }

    async fn drain(&mut self) -> Result<(), UxpError> { self.replies().try_for_each(|_| ready(Ok(()))).await }

    fn replies(&mut self) -> impl Stream<Item = Result<(String, Map<String, Value>), UxpError>> + Unpin {
        let (request, client) = (self.requests, self.client);
        frames(&mut self.socket).try_filter_map(move |frame| {
            ready(match frame {
                Frame::Reply { request_id, error, answer } if request_id == request => Ok(Some((error, answer))),
                Frame::DidRemoveRuntimeClient { id } if id == client => Err(UxpError::Disconnected { id }),
                Frame::DidAddRuntimeClient { .. } | Frame::DidRemoveRuntimeClient { .. } | Frame::DidCompleteConnection | Frame::Reply { .. } | Frame::Other => Ok(None),
            })
        })
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SESSION_LIFECYCLE]

pub(crate) async fn attach(target: Utf8PathBuf, tools: DeveloperTools, quit: CancellationToken, opened: oneshot::Sender<Result<SocketAddr, UxpError>>) {
    let entry = script_host(&target);
    let reload = (entry == Entry::Plugin).then(CancellationToken::new);
    #[cfg(target_os = "macos")]
    let mut owned = None;
    let (mut loaded, mut inspector, mut waiting) = (None, None, Some(opened));

    let run = async {
        let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await?;
        let (action, wanted, fields) = match &entry {
            Entry::Script { app, folder, name } => ("runScript", vec![(*app).to_owned()], json!({ "params": { "provider": { "type": "disk", "path": folder }, "fileName": name, "userArgs": [] } })),
            Entry::Plugin => {
                let path = target.join("manifest.json");
                let Manifest { host } = decode(path.as_str(), &fs_err::tokio::read_to_string(&path).await?)?;
                let fields = json!({ "params": { "provider": { "type": "disk", "path": target } }, "breakOnStart": false });
                ("load", host.into_iter().map(|host| host.app).collect(), fields)
            }
        };

        let (service, session) = loaded.insert(
            answered(async {
                let connecting = async {
                    let (stream, starting) = cfg_select! {
                        target_os = "macos" => tools.connect(&mut owned).await?,
                        _ => tools.connect().await?,
                    };
                    Service::connect(stream, &wanted, starting).await
                };
                let mut service = quit.run_until_cancelled(connecting).await.ok_or(UxpError::Abandoned)??;
                let session = service.request::<Loaded>(action, fields).await?;
                Ok((service, session))
            })
            .await?,
        );

        let runtime = inspector.insert(
            answered(async {
                let Debugged { wsdebug_url } = service.request("debug", &*session).await?;
                let stream = TcpStream::connect(service.socket.get_ref().peer_addr()?).await?;
                Ok(client_async(wsdebug_url.replacen("ws=", "ws://", 1), stream).await?.0)
            })
            .await?,
        );
        answered(inspector::start(runtime, &entry)).await?;

        let served = listener.local_addr()?;
        waiting.take().is_some_and(|sender| sender.send(Ok(served)).is_ok()).ok_or(UxpError::Abandoned)?;
        let accepting = async { Ok(accept_async(listener.accept().await?.0).await?) };
        let accepted = tokio::select! {
            accepted = quit.run_until_cancelled(answered(accepting)) => accepted.transpose(),
            drained = service.drain() => drained.and(Err(UxpError::Closed)),
        }?;
        OptionFuture::from(accepted.map(|client| relay_plugin(service, session, runtime, client, reload.as_ref(), &quit))).await.unwrap_or(Ok(()))
    }
    .await;

    let connected = !matches!(run, Err(UxpError::Disconnected { .. }));
    let disabled = OptionFuture::from(inspector.as_mut().filter(|runtime| connected && !runtime.is_terminated()).map(|runtime| answered(inspector::disable(runtime)))).await;
    let unloading = loaded.as_mut().filter(|_| connected && entry == Entry::Plugin);
    let unloaded = OptionFuture::from(unloading.map(|(service, session)| answered(service.request::<IgnoredAny>("unload", &*session)))).await;
    iter::chain(disabled, unloaded.map(|outcome| outcome.map(drop))).filter_map(Result::err).for_each(report);
    #[cfg(target_os = "macos")]
    {
        let _exclusive = OptionFuture::from(owned.is_some().then(|| tools.launched.lock())).await;
        let app = owned.and_then(Arc::into_inner);
        let pid = app.as_ref().and_then(|app| u32::try_from(app.processIdentifier()).ok()).and_then(NonZero::new);
        match (app.map(|app| (app.terminate(), app)), pid) {
            (Some((true, _)), Some(pid)) => answered(async { Ok(rasm_processes::exited(pid).await?) }).await.unwrap_or_else(report),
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

pub(crate) fn script_host(target: &Utf8Path) -> Entry<'_> {
    let app = match target.extension() {
        Some("idjs") => Some("ID"),
        Some("psjs") => Some("PS"),
        Some(_) | None => None,
    };
    let script = app.zip(target.parent()).zip(target.file_name()).map(|((app, folder), name)| Entry::Script { app, folder, name });
    script.unwrap_or(Entry::Plugin)
}

async fn relay_plugin(
    service: &mut Service,
    session: &mut Loaded,
    runtime: &mut WebSocketStream<TcpStream>,
    mut debugger: WebSocketStream<TcpStream>,
    reload: Option<&CancellationToken>,
    quit: &CancellationToken,
) -> Result<(), UxpError> {
    let mut relaying = pin!(quit.run_until_cancelled(inspector::relay(runtime, &mut debugger, reload.cloned())));
    tokio::select! {
        ended = &mut relaying => ended.unwrap_or(Ok(())),
        drained = service.drain() => drained,
        Some(()) = OptionFuture::from(reload.map(CancellationToken::cancelled)) => {
            let (replacement, interruption) = {
                let mut reloading = pin!(answered(service.request::<Loaded>("reload", &*session)));
                tokio::select! {
                    result = &mut reloading => (result, None),
                    ended = &mut relaying => (reloading.await, Some(ended)),
                }
            };
            *session = replacement?;
            match interruption {
                Some(ended) => ended.unwrap_or(Ok(())),
                None => tokio::select! {
                    ended = &mut relaying => ended.unwrap_or(Ok(())),
                    closed = service.drain() => closed,
                },
            }
        }
    }
}

async fn answered<T>(waiting: impl Future<Output = Result<T, UxpError>>) -> Result<T, UxpError> {
    const ANSWERED: Duration = Duration::from_secs(20);
    time::timeout(ANSWERED, waiting).await.map_err(|source| UxpError::Unanswered { limit: ANSWERED, source })?
}

fn report(error: UxpError) {
    tracing::warn!({ EXCEPTION_MESSAGE } = %Report::new(error), "UXP session ended with a failure");
}

// --- [MESSAGES]

fn frames(socket: &mut WebSocketStream<TcpStream>) -> impl Stream<Item = Result<Frame, UxpError>> + Unpin { texts(socket).and_then(|text| ready(decode("UXP Developer Tools frame", &text))) }

fn texts(socket: impl Stream<Item = Result<Message, tungstenite::Error>> + Unpin) -> impl Stream<Item = Result<Utf8Bytes, UxpError>> + Unpin {
    socket.map_err(UxpError::from).try_filter_map(|message| {
        ready(Ok(match message {
            Message::Text(text) => Some(text),
            Message::Binary(_) | Message::Ping(_) | Message::Pong(_) | Message::Close(_) | Message::Frame(_) => None,
        }))
    })
}

fn decode<T>(subject: &str, text: &str) -> Result<T, UxpError>
where T: DeserializeOwned {
    decoded(text.as_bytes()).map_err(|source| UxpError::Decoded { subject: subject.to_owned(), source })
}

fn text(message: &Value) -> Message { Message::text(message.to_string()) }
