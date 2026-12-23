use core::future::ready;
use core::mem;
use core::pin::pin;
use core::time::Duration;
use std::error::Report;
use std::sync::Arc;

use backon::{BackoffBuilder as _, ExponentialBuilder};
use futures::future::{OptionFuture, join};
use futures::stream::FuturesUnordered;
use futures::{FutureExt as _, StreamExt as _, TryStreamExt as _, stream};
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use rasm_mcp::errors::{ToolError, fail, refuse};
use rasm_mcp::hub::uses_legacy_lifecycle;
use rasm_mcp::{McpError, Progress, Publisher};
use rmcp::model::{
    CallToolRequest, CallToolRequestParams, CallToolResponse, CancelTaskParams, CancelTaskRequest, ClientRequest, ClientResult, CompleteRequest, CompleteRequestParams, CompleteResult, CustomRequest,
    CustomResult, DEFAULT_MRTR_MAX_ROUNDS, DiscoverResult, GetMeta as _, GetPromptRequest, GetPromptRequestParams, GetPromptResponse, GetSkillRequest, GetSkillRequestParams, GetSkillResult,
    GetTaskParams, GetTaskRequest, GetTaskResult, InitializeRequestParams, InitializeResult, InputRequest, InputRequiredResult, InputResponses, ListPromptsRequest, ListPromptsResult,
    ListResourceTemplatesRequest, ListResourceTemplatesResult, ListResourcesRequest, ListResourcesResult, ListSkillsRequest, ListSkillsResult, ListToolsRequest, ListToolsResult,
    PaginatedRequestParams, ReadResourceDirectoryRequest, ReadResourceDirectoryRequestParams, ReadResourceDirectoryResult, ReadResourceRequest, ReadResourceRequestParams, ReadResourceResponse,
    RequestMetaObject, ServerConfig, ServerNotification, ServerPeerInfo, ServerRequest, ServerResult, SubscriptionFilter, UpdateTaskParams, UpdateTaskRequest,
};
use rmcp::service::{PeerRequestOptions, RequestContext};
use rmcp::{ErrorData, Peer, RoleClient, RoleServer, ServerHandler, ServiceError};
use tokio::sync::{broadcast, mpsc, oneshot, watch};
use tokio::time::{self, Instant};
use tokio_util::sync::CancellationToken;
use tokio_util::task::TaskTracker;
use tracing::Instrument as _;

use super::errors::{Outage, ProxyError};
use super::generation::{Generation, Termination, answer};
use super::{Route, State};
use crate::command::{Command, Timeouts};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug)]
pub(super) struct Callback {
    pub(super) request: ServerRequest,
    pub(super) response: oneshot::Sender<Result<ClientResult, ErrorData>>,
}

impl Callback {
    async fn reply(mut self, peer: &Peer<RoleServer>, finished: &CancellationToken) {
        let replied = ask(peer, self.request, async {
            tokio::select! {
                () = finished.cancelled() => {}
                () = self.response.closed() => {}
            }
        })
        .await;
        let _sent = self.response.send(replied.map_err(refuse));
    }
}

#[derive(Debug)]
pub(super) struct Caller {
    pub(super) callbacks: Option<mpsc::Sender<Callback>>,
    pub(super) key: (String, Option<String>),
}

impl Caller {
    async fn drive<F>(generation: &Generation, context: &RequestContext<RoleServer>, incoming: ClientRequest, exchange: impl Fn(ClientRequest) -> F + Send + Sync) -> Result<ServerResult, ErrorData>
    where F: Future<Output = Result<ServerResult, ErrorData>> + Send {
        const PACING: ExponentialBuilder = ExponentialBuilder::new().with_min_delay(Duration::from_millis(50)).with_max_delay(Duration::from_millis(250)).with_max_times(DEFAULT_MRTR_MAX_ROUNDS);
        let exhausted = || refuse(ServiceError::InputRequiredRoundsExceeded { max_rounds: DEFAULT_MRTR_MAX_ROUNDS });
        let round = async |mut request: ClientRequest, (index, pause)| match exchange(request.clone()).await {
            Ok(ServerResult::InputRequiredResult(required)) if index + 1 < DEFAULT_MRTR_MAX_ROUNDS => {
                {
                    let round = context.ct.child_token();
                    let mut resumed = pin!(Self::resume(&context.peer, &mut request, required, pause, &round));
                    tokio::select! {
                        biased;
                        () = generation.stopping.cancelled() => {
                            round.cancel();
                            resumed.await.unwrap_or_else(|error| tracing::debug!(error = %error.message, "closing input round"));
                            Err(Err(generation.disconnected(Outage::Dropped, &context.ct).await))
                        }
                        result = &mut resumed => result.map_err(Err),
                    }
                }?;
                Ok(request)
            }
            Ok(ServerResult::InputRequiredResult(_)) => Err(Err(exhausted())),
            answered => Err(answered),
        };
        stream::iter(PACING.build().enumerate().map(Ok)).try_fold(incoming, round).await.err().unwrap_or_else(|| Err(exhausted()))
    }

    async fn resume(peer: &Peer<RoleServer>, request: &mut ClientRequest, required: InputRequiredResult, pause: Duration, cancelled: &CancellationToken) -> Result<(), ErrorData> {
        let (input_responses, request_state) = match request {
            ClientRequest::CallToolRequest(CallToolRequest { params: CallToolRequestParams { input_responses, request_state, .. }, .. })
            | ClientRequest::GetPromptRequest(GetPromptRequest { params: GetPromptRequestParams { input_responses, request_state, .. }, .. })
            | ClientRequest::ReadResourceRequest(ReadResourceRequest { params: ReadResourceRequestParams { input_responses, request_state, .. }, .. }) => Ok((input_responses, request_state)),
            _ => Err(refuse(ServiceError::UnexpectedResponse)),
        }?;

        let round = cancelled.child_token();
        let answers = required.input_requests.into_iter().flatten().map(async |(name, input)| {
            let asked = match input {
                InputRequest::CreateMessage(message) => Ok(ServerRequest::CreateMessageRequest(message)),
                InputRequest::Elicitation(elicitation) => Ok(ServerRequest::ElicitRequest(elicitation)),
                InputRequest::ListRoots(roots) => Ok(ServerRequest::ListRootsRequest(roots)),
                _ => Err(refuse(ServiceError::UnexpectedResponse)),
            }?;
            let answered = ask(peer, asked, round.cancelled()).await.map_err(refuse)?;
            serde_json::to_value(answered).map(|answered| (name, answered)).map_err(fail)
        });
        let mut pending = answers.collect::<FuturesUnordered<_>>();
        let responses = match (&mut pending).try_collect::<InputResponses>().await {
            Ok(responses) => Ok(responses),
            Err(error) => {
                round.cancel();
                pending.for_each(async |_| {}).await;
                Err(error)
            }
        }?;

        *input_responses = match responses {
            responses if responses.is_empty() => cancelled.run_until_cancelled(time::sleep(pause)).await.map(|()| None).ok_or_else(|| refuse(ServiceError::Cancelled { reason: None }))?,
            responses => Some(responses),
        };
        *request_state = required.request_state;
        Ok(())
    }
}

#[derive(Clone, Debug)]
pub(super) struct Relay {
    pub(super) command: Arc<Command>,
    pub(super) timeouts: Timeouts,

    pub(super) stopping: CancellationToken,
    pub(super) tasks: TaskTracker,

    pub(super) state: watch::Sender<State>,
    pub(super) notifier: broadcast::Sender<ServerNotification>,
}

impl Relay {
    async fn forward(&self, mut incoming: ClientRequest, context: RequestContext<RoleServer>) -> Result<ServerResult, ErrorData> {
        *incoming.get_meta_mut() = context.meta.clone();
        let target = match &incoming {
            ClientRequest::CallToolRequest(call) => Some(&*call.params.name),
            ClientRequest::GetPromptRequest(prompt) => Some(prompt.params.name.as_str()),
            ClientRequest::ReadResourceRequest(read) => Some(read.params.uri.as_str()),
            _ => None,
        };
        let legacy = uses_legacy_lifecycle(&context);
        let (dispatch, callbacks) = legacy.then(|| mpsc::channel(1)).unzip();
        let caller = Arc::new(Caller { callbacks: dispatch, key: (incoming.method().to_owned(), target.map(str::to_owned)) });
        let (generation, (peer, info), registration) =
            self.reach(&context.ct, |generation| generation.register(&caller).map(|(connection, registration)| (generation.clone(), connection, registration))).await?;

        let meta = context.client_info().zip(context.client_capabilities()).map(|(client, capabilities)| RequestMetaObject::with_client_context(info.protocol_version.clone(), client, capabilities));
        let progress = Progress::default();
        let exchange = |request| {
            let mut options = PeerRequestOptions::default();
            options.meta.clone_from(&meta);
            self.exchange(&generation, &peer, request, options, &context.ct, &progress)
        };
        let finished = context.ct.child_token();
        let served = async {
            let served = match (&caller.key.1, legacy, info.protocol_version.has_initialize()) {
                (Some(_), true, false) => Caller::drive(&generation, &context, incoming, exchange).await,
                _ => exchange(incoming).await,
            };
            drop(registration);
            finished.cancel();
            served
        };

        let callbacks = OptionFuture::from(callbacks.map(async |mut queued| {
            stream::poll_fn(|task| queued.poll_recv(task)).take_until(finished.cancelled()).for_each_concurrent(None, |callback: Callback| callback.reply(&context.peer, &finished)).await;
        }));
        Box::pin(join(progress.relay(&context, served), callbacks)).await.0
    }

    async fn exchange(
        &self,
        generation: &Arc<Generation>,
        peer: &Peer<RoleClient>,
        request: ClientRequest,
        options: PeerRequestOptions,
        cancelled: &CancellationToken,
        progress: &Progress,
    ) -> Result<ServerResult, ErrorData> {
        let sent = tokio::select! {
            biased;
            () = cancelled.cancelled() => Err(ServiceError::Cancelled { reason: None }),
            () = generation.stopping.cancelled() => Err(ServiceError::TransportClosed),
            opened = peer.send_cancellable_request(request, options) => opened,
        };
        let (outage, result) = match sent {
            Ok(handle) => (Outage::Dropped, generation.receive(handle, cancelled, progress).await),
            Err(error) => (Outage::Down, Err(error)),
        };
        match result {
            Ok(answer) => {
                generation.hear();
                self.state.send_if_modified(|held| matches!(&held.route, Route::Active(current) if Arc::ptr_eq(current, generation)) && mem::take(&mut held.failures) > 0);
                Ok(answer)
            }
            Err(ServiceError::McpError(refused)) => {
                generation.hear();
                Err(refused)
            }
            Err(error) => Err(generation.refusal(outage, error, cancelled).await),
        }
    }

    async fn reach<T>(&self, cancelled: &CancellationToken, mut take: impl FnMut(&Arc<Generation>) -> Option<T>) -> Result<T, ErrorData> {
        let mut states = self.state.subscribe();
        states.mark_changed();
        let changes = stream::unfold(states, async |mut watched| {
            watched.changed().await.ok()?;
            Some(((), watched))
        });
        let ready = changes.filter_map(|()| {
            let held = self.state.borrow();
            ready(match &held.route {
                Route::Stopped => Some(Err(McpError::Stopping.into())),
                Route::Active(generation) if generation.available() => take(generation).map(Ok),
                Route::Active(_) => None,
                Route::Down { retry_at, cause } if *retry_at > Instant::now() => Some(Err(ToolError(ProxyError::Unavailable { outage: Outage::Down, cause }).into())),
                Route::Idle | Route::Down { .. } => {
                    drop(held);
                    self.start();
                    None
                }
            })
        });
        let mut ready = pin!(ready);
        let reached = self.stopping.run_until_cancelled(ready.next());
        cancelled.run_until_cancelled(reached).await.ok_or_else(|| refuse(ServiceError::Cancelled { reason: None }))?.flatten().unwrap_or_else(|| Err(McpError::Stopping.into()))
    }

    fn start(&self) {
        self.state.send_if_modified(|held| match &held.route {
            Route::Down { retry_at, .. } if *retry_at > Instant::now() => false,
            Route::Idle | Route::Down { .. } => {
                let generation = Generation::new(self.stopping.child_token());
                let span = tracing::info_span!(parent: None, "server", program = %self.command.program.display(), directory = %self.command.directory.display());
                drop(self.tasks.spawn(generation.clone().run(self.clone()).instrument(span)));
                held.route = Route::Active(generation);
                held.starts = held.starts.saturating_add(1);
                true
            }
            Route::Active(_) | Route::Stopped => false,
        });
    }

    pub(super) fn finished(&self, generation: &Arc<Generation>, ended: &Termination) {
        self.state.send_if_modified(|held| match &held.route {
            Route::Active(current) if Arc::ptr_eq(current, generation) => {
                held.launch = generation.launch.lock().clone();
                held.route = match ended {
                    Termination::Retired => Route::Idle,
                    Termination::Stopped => Route::Stopped,
                    Termination::Failed(cause) => {
                        let down = Route::backoff(cause.clone(), held.failures);
                        held.failures = held.failures.saturating_add(1);
                        down
                    }
                };
                true
            }
            Route::Active(_) | Route::Idle | Route::Down { .. } | Route::Stopped => {
                held.draining.retain(|old| !Arc::ptr_eq(old, generation));
                false
            }
        });
    }

    pub(super) fn follow(&self, requested: SubscriptionFilter) -> impl Future<Output = ()> + Send + 'static + use<> {
        Box::pin(
            stream::unfold((self.state.subscribe(), self.notifier.clone(), requested), async |(mut state, notifier, filter)| {
                let generation = state.wait_for(|held| held.route.active().is_some_and(|generation| generation.available())).await.ok()?.route.active()?.clone();
                let connection = generation.ready.get()?;
                let changed = {
                    let mut replaced = pin!(state.wait_for(|held| !held.route.active().is_some_and(|current| Arc::ptr_eq(current, &generation))).map(|changed| changed.is_ok()));
                    let following = generation.stopping.run_until_cancelled(generation.follow(connection, &notifier, &filter));
                    tokio::select! {
                        changed = &mut replaced => changed,
                        result = following => {
                            result.and_then(|result| result.inspect_err(|error| tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(error), "server subscription failed")).ok());
                            replaced.await
                        }
                    }
                };
                changed.then_some(((), (state, notifier, filter)))
            })
            .for_each(ready),
        )
    }
}

macro_rules! forward {
    (@optional $request:ident, $params:ident) => { $request { params: $params, ..Default::default() } };
    (@binding (), $result:ident) => { _ };
    (@binding $answer:ident, $result:ident) => { $result };
    (@answer (), $result:ident) => { () };
    (@answer $answer:ident, $result:ident) => { $result.into() };
    (@$build:ident $request:ident, $params:ident) => { $request::$build($params) };
    ($($method:ident($params:ty) $build:ident $request:ident -> $answer:tt { $($variant:ident),+ };)*) => {$(
        async fn $method(&self, request: $params, context: RequestContext<RoleServer>) -> Result<$answer, ErrorData> {
            match self.forward(ClientRequest::$request(forward!(@$build $request, request)), context).await? {
                $(ServerResult::$variant(forward!(@binding $answer, result)) => Ok(forward!(@answer $answer, result)),)+
                _ => Err(refuse(ServiceError::UnexpectedResponse)),
            }
        }
    )*};
}

impl ServerHandler for Relay {
    fn get_info(&self) -> ServerConfig { self.state.borrow().last.as_ref().map_or_default(|(info, _)| server_config(info)) }

    async fn discover(&self, context: RequestContext<RoleServer>) -> Result<DiscoverResult, ErrorData> {
        let info = self.reach(&context.ct, |generation| generation.ready.get().map(|(_, info)| info.clone())).await?;
        Ok(DiscoverResult::from_server_info(self.supported_protocol_versions().into_owned(), server_config(&info)))
    }

    async fn initialize(&self, request: InitializeRequestParams, context: RequestContext<RoleServer>) -> Result<InitializeResult, ErrorData> {
        self.reach(&context.ct, |_| Some(())).await?;
        let negotiated = self.negotiate_initialize(&request);
        context.peer.set_peer_info(request);
        negotiated
    }

    forward! {
        complete(CompleteRequestParams) new CompleteRequest -> CompleteResult { CompleteResult };
        get_prompt(GetPromptRequestParams) new GetPromptRequest -> GetPromptResponse { GetPromptResult, InputRequiredResult };
        list_prompts(Option<PaginatedRequestParams>) optional ListPromptsRequest -> ListPromptsResult { ListPromptsResult };
        list_resources(Option<PaginatedRequestParams>) optional ListResourcesRequest -> ListResourcesResult { ListResourcesResult };
        list_resource_templates(Option<PaginatedRequestParams>) optional ListResourceTemplatesRequest -> ListResourceTemplatesResult { ListResourceTemplatesResult };
        read_resource(ReadResourceRequestParams) new ReadResourceRequest -> ReadResourceResponse { ReadResourceResult, InputRequiredResult };
        call_tool(CallToolRequestParams) new CallToolRequest -> CallToolResponse { CallToolResult, CreateTaskResult, InputRequiredResult };
        list_tools(Option<PaginatedRequestParams>) optional ListToolsRequest -> ListToolsResult { ListToolsResult };
        get_task(GetTaskParams) new GetTaskRequest -> GetTaskResult { GetTaskResult };
        update_task(UpdateTaskParams) new UpdateTaskRequest -> () { TaskAckResult, EmptyResult };
        cancel_task(CancelTaskParams) new CancelTaskRequest -> () { TaskAckResult, EmptyResult };
        list_skills(Option<PaginatedRequestParams>) optional ListSkillsRequest -> ListSkillsResult { ListSkillsResult };
        get_skill(GetSkillRequestParams) new GetSkillRequest -> GetSkillResult { GetSkillResult };
        read_resource_directory(ReadResourceDirectoryRequestParams) new ReadResourceDirectoryRequest -> ReadResourceDirectoryResult { ListResourcesResult };
        on_custom_request(CustomRequest) from CustomRequest -> CustomResult { CustomResult };
    }
}

impl Publisher for Relay {
    fn subscribe(&self, uri: &str) -> Result<impl Future<Output = ()> + Send + 'static, McpError> { Ok(self.follow(SubscriptionFilter::builder().resource_subscription(uri).build())) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn server_config(info: &ServerPeerInfo) -> ServerConfig {
    let server = info.server_info.clone().unwrap_or_else(|| rasm_mcp::implementation!());
    let mut config = ServerConfig::new(info.capabilities.clone()).with_server_info(server);
    config.capabilities.logging = None;
    config.instructions.clone_from(&info.instructions);
    config.meta.clone_from(&info.meta);
    config
}

async fn ask(peer: &Peer<RoleServer>, request: ServerRequest, cancelled: impl Future<Output = ()>) -> Result<ClientResult, ServiceError> {
    let mut cancelled = pin!(cancelled);
    let opened = tokio::select! {
        biased;
        () = &mut cancelled => Err(ServiceError::Cancelled { reason: None }),
        opened = peer.send_cancellable_request(request, PeerRequestOptions::default()) => opened,
    }?;
    answer(opened, cancelled).await
}
