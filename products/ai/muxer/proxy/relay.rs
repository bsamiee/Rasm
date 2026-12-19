use core::future::ready;
use core::mem::{self, DropGuard};
use core::pin::pin;
use core::ptr;
use core::time::Duration;
use std::error::Report;
use std::sync::nonpoison::Mutex;
use std::sync::{Arc, Weak};

use backon::{BackoffBuilder as _, ExponentialBuilder};
use futures::future::{OptionFuture, join};
use futures::stream::FuturesUnordered;
use futures::{FutureExt as _, StreamExt as _, TryFutureExt as _, TryStreamExt as _, stream};
use itertools::Itertools as _;
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use rasm_mcp::errors::{ToolError, fail, refuse};
use rasm_mcp::hub::uses_legacy_lifecycle;
use rasm_mcp::{McpError, Progress, Publisher};
use rmcp::model::{
    CallToolRequest, CallToolRequestParams, CallToolResponse, CancelTaskParams, CancelTaskRequest, ClientRequest, ClientResult, CompleteRequest, CompleteRequestParams, CompleteResult, CustomRequest,
    CustomResult, DEFAULT_MRTR_MAX_ROUNDS, DiscoverResult, GetMeta as _, GetPromptRequest, GetPromptRequestParams, GetPromptResponse, GetSkillRequest, GetSkillRequestParams, GetSkillResult,
    GetTaskParams, GetTaskRequest, GetTaskResult, InitializeRequestParams, InitializeResult, InputRequest, InputRequiredResult, InputResponses, ListPromptsRequest, ListPromptsResult,
    ListResourceTemplatesRequest, ListResourceTemplatesResult, ListResourcesRequest, ListResourcesResult, ListSkillsRequest, ListSkillsResult, ListToolsRequest, ListToolsResult,
    PaginatedRequestParams, PingRequest, ReadResourceDirectoryRequest, ReadResourceDirectoryRequestParams, ReadResourceDirectoryResult, ReadResourceRequest, ReadResourceRequestParams,
    ReadResourceResponse, RequestMetaObject, ResultType, ServerConfig, ServerNotification, ServerRequest, ServerResult, SubscriptionFilter, UpdateTaskParams, UpdateTaskRequest,
};
use rmcp::service::{PeerRequestOptions, RequestContext};
use rmcp::{ErrorData, Peer, RoleClient, RoleServer, ServerHandler, ServiceError};
use tokio::sync::{Notify, broadcast, mpsc, oneshot, watch};
use tokio::time::{self, Instant};
use tokio_util::sync::CancellationToken;

use super::errors::{Cause, Outage, ProxyError, RouteRefusal};
use super::generation::{Generation, answer};
use super::{Server, State};
use crate::command::{Command, Launch};

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug)]
pub(super) struct Caller {
    callbacks: Option<mpsc::Sender<Callback>>,
    key: (String, Option<String>),
}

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

impl Caller {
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
        let responses = answers
            .collect::<FuturesUnordered<_>>()
            .inspect(|answer| {
                answer.is_err().then(|| round.cancel());
            })
            .collect::<Vec<_>>()
            .await
            .into_iter()
            .collect::<Result<InputResponses, _>>()?;
        *input_responses = match responses {
            responses if responses.is_empty() => cancelled.run_until_cancelled(time::sleep(pause)).await.map(|()| None).ok_or_else(|| refuse(ServiceError::Cancelled { reason: None }))?,
            responses => Some(responses),
        };
        *request_state = required.request_state;
        Ok(())
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

#[derive(Debug)]
pub(super) struct Relay {
    pub(super) command: Arc<Command>,
    pub(super) launch: Mutex<Launch>,
    pub(super) state: watch::Sender<State>,
    pub(super) demand: Notify,
    pub(super) notifier: broadcast::Sender<ServerNotification>,
}

impl Relay {
    // --- [STATE]

    async fn reach<T>(&self, mut take: impl FnMut(&mut State) -> Option<T>) -> Result<T, ErrorData> {
        let woken = stream::once(ready(())).chain(stream::unfold(self.state.subscribe(), async |mut state| {
            state.changed().await.ok()?;
            Some(((), state))
        }));
        let reached = woken.filter_map(|()| {
            let mut taken = None;
            self.state.send_if_modified(|held| {
                let (result, changed) = match &held.server {
                    Server::Up { linger: Some(_), .. } => {
                        let found = take(held);
                        let changed = found.is_some();
                        (found.map(Ok), changed)
                    }
                    Server::Down { cause } => (Some(Err(ToolError(ProxyError::Unavailable { outage: Outage::Down, cause }).into())), false),
                    Server::Idle { .. } => {
                        held.server = Server::Starting;
                        self.demand.notify_one();
                        (None, true)
                    }
                    Server::Starting | Server::Up { .. } => (None, false),
                    Server::Stopped => (Some(Err(McpError::Stopping.into())), false),
                };
                taken = result;
                changed
            });
            ready(taken)
        });
        pin!(reached).next().await.unwrap_or_else(|| Err(McpError::Stopping.into()))
    }

    pub(super) fn hear(&self) {
        self.state.send_if_modified(|held| {
            held.heard = Instant::now();
            false
        });
    }

    pub(super) fn caller(&self, method: &str) -> Result<mpsc::Sender<Callback>, ErrorData> {
        let routed = match &self.state.borrow().calls {
            deref!([caller]) => caller.callbacks.clone().ok_or(RouteRefusal::InputRequired),
            deref!([]) => Err(RouteRefusal::Idle),
            deref!([_, _, ..]) => Err(RouteRefusal::CallerAmbiguous),
        };
        routed.map_err(|reason| ToolError(ProxyError::Unrouted { method: method.to_owned(), reason }).into())
    }

    pub(super) async fn retired(&self) {
        let woken = stream::unfold(self.state.subscribe(), async |mut state| {
            let at = state.borrow_and_update().due().map(|(at, _)| at);
            let awoken = tokio::select! {
                Some(()) = OptionFuture::from(at.map(time::sleep_until)) => Ok(()),
                changed = state.changed() => changed,
            };
            awoken.ok()?;
            Some(((), state))
        });
        woken
            .any(|()| {
                ready(self.state.send_if_modified(|held| match held.due() {
                    Some((at, stop)) if at <= Instant::now() => {
                        stop.cancel();
                        true
                    }
                    Some(_) | None => false,
                }))
            })
            .await;
    }

    pub(super) async fn halted(&self, peer: &Peer<RoleClient>) -> bool {
        const QUIET: Duration = Duration::from_mins(2);
        const PING: Duration = Duration::from_mins(1);
        let quiet = stream::unfold(self.state.subscribe(), async |mut state| {
            let heard = state.wait_for(|held| !held.calls.is_empty()).await.ok()?.heard;
            let lapsed = match time::timeout_at(heard + QUIET, state.changed()).await {
                Ok(changed) => {
                    changed.ok()?;
                    None
                }
                Err(time::error::Elapsed { .. }) => {
                    let held = state.borrow_and_update();
                    (held.heard == heard && !held.calls.is_empty()).then(|| (heard, held.calls.clone()))
                }
            };
            Some((lapsed, state))
        });
        quiet
            .filter_map(ready)
            .any(async |(heard, waiting)| {
                let retry_at = Instant::now() + PING;
                let sending = peer.send_cancellable_request(PingRequest::default().into(), PeerRequestOptions::default());
                let response = match time::timeout_at(retry_at, sending).await {
                    Ok(Ok(mut probe)) => {
                        probe.options.timeout = Some(retry_at.saturating_duration_since(Instant::now()));
                        probe.await_response().await
                    }
                    Ok(Err(error)) => Err(error),
                    Err(time::error::Elapsed { .. }) => Err(ServiceError::Timeout { timeout: PING }),
                };
                match response {
                    Ok(_) | Err(ServiceError::McpError(_)) => {
                        let answered = waiting.iter().map(|caller| caller.key.clone());
                        self.state.send_modify(|held| {
                            held.responsive.extend(answered);
                            held.heard = Instant::now();
                        });
                        false
                    }
                    Err(unanswered) => {
                        let halted = {
                            let held = self.state.borrow();
                            held.heard == heard && !held.calls.is_empty() && waiting.iter().all(|caller| held.responsive.contains(&caller.key))
                        };
                        tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(&unanswered), halted, "server probe unanswered");
                        OptionFuture::from((!halted).then(|| time::sleep_until(retry_at))).await;
                        halted
                    }
                }
            })
            .await
    }

    pub(super) async fn backoff(&self, cause: Arc<[Cause]>) {
        const CEILING: Duration = Duration::from_mins(5);
        const RESTART: ExponentialBuilder = ExponentialBuilder::new().with_min_delay(Duration::from_secs(1)).with_max_delay(CEILING).without_max_times();
        let failures = self.state.borrow().failures;
        let delay = RESTART.build().enumerate().find_map(|(attempt, delay)| (attempt == failures || delay == CEILING).then_some(delay)).unwrap_or(CEILING);
        tracing::debug!({ EXCEPTION_MESSAGE } = %cause.iter().format(", "), failures, ?delay, "server down");
        self.state.send_modify(|held| {
            held.server = Server::Down { cause: cause.clone() };
            held.failures = failures.saturating_add(1);
        });
        time::sleep(delay).await;
        self.state.send_modify(|held| held.server = Server::Idle { cause: Some(cause) });
    }

    pub(super) fn follow(&self, requested: SubscriptionFilter) -> impl Future<Output = ()> + Send + 'static + use<> {
        stream::unfold((self.state.subscribe(), Weak::<Generation>::new(), self.notifier.clone(), requested), async |(mut state, previous, notifier, filter)| {
            let newer = |held: &State| held.serving().is_some_and(|uplink| !ptr::eq(previous.as_ptr(), Arc::as_ptr(uplink)));
            let uplink = state.wait_for(newer).await.ok()?.serving().cloned()?;
            let followed = uplink.follow(&notifier, &filter).unwrap_or_else(|error| tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(&error), "server subscription failed"));
            uplink.stopping.run_until_cancelled(followed).await;
            Some(((), (state, Arc::downgrade(&uplink), notifier, filter)))
        })
        .for_each(ready)
    }

    // --- [FORWARDING]

    async fn forward(&self, mut incoming: ClientRequest, context: RequestContext<RoleServer>) -> Result<ServerResult, ErrorData> {
        const PACING: ExponentialBuilder = ExponentialBuilder::new().with_min_delay(Duration::from_millis(50)).with_max_delay(Duration::from_millis(250)).with_max_times(DEFAULT_MRTR_MAX_ROUNDS);
        *incoming.get_meta_mut() = context.meta.clone();
        let target = match &incoming {
            ClientRequest::CallToolRequest(call) => Some(&*call.params.name),
            ClientRequest::GetPromptRequest(prompt) => Some(prompt.params.name.as_str()),
            ClientRequest::ReadResourceRequest(read) => Some(read.params.uri.as_str()),
            _ => None,
        };
        let initialized = uses_legacy_lifecycle(&context);
        let (dispatch, callbacks) = initialized.then(|| mpsc::channel(1)).unzip();
        let caller = Arc::new(Caller { callbacks: dispatch, key: (incoming.method().to_owned(), target.map(str::to_owned)) });
        let admitted = self.reach(|held| {
            let uplink = held.serving().cloned()?;
            held.calls.is_empty().then(|| held.heard = Instant::now());
            held.calls.push(caller.clone());
            Some(uplink)
        });
        let uplink = context.ct.run_until_cancelled(admitted).await.ok_or_else(|| refuse(ServiceError::Cancelled { reason: None }))??;
        let uplink = DropGuard::new(uplink, |_| {
            self.state.send_if_modified(|held| {
                held.calls.iter().position(|call| Arc::ptr_eq(call, &caller)).is_some_and(|index| {
                    drop(held.calls.swap_remove(index));
                    held.touched = Instant::now();
                    true
                })
            });
        });
        let meta =
            context.client_info().zip(context.client_capabilities()).map(|(client, capabilities)| RequestMetaObject::with_client_context(uplink.info.protocol_version.clone(), client, capabilities));
        let progress = Progress::default();
        let confirmed = |held: &mut State| match held.serving() {
            Some(current) if Arc::ptr_eq(current, &uplink) => {
                held.heard = Instant::now();
                mem::take(&mut held.failures) > 0
            }
            Some(_) | None => false,
        };
        let exchange = async |request, metadata| {
            let mut options = PeerRequestOptions::default();
            options.meta = metadata;
            let sent = tokio::select! {
                biased;
                () = context.ct.cancelled() => Err(ServiceError::Cancelled { reason: None }),
                () = uplink.stopping.cancelled() => Err(ServiceError::TransportClosed),
                opened = uplink.peer.send_cancellable_request(request, options) => opened,
            };
            let (outage, result) = match sent {
                Ok(handle) => (Outage::Dropped, uplink.receive(handle, &context.ct, &progress).await),
                Err(error) => (Outage::Down, Err(error)),
            };
            match result {
                Ok(answer) => {
                    self.state.send_if_modified(confirmed);
                    Ok(answer)
                }
                Err(ServiceError::McpError(refused)) => {
                    self.hear();
                    Err(refused)
                }
                Err(error) => Err(uplink.refusal(outage, error, &context.ct).await),
            }
        };
        let resume = async |mut request: ClientRequest, required, pause| {
            let round = context.ct.child_token();
            let result = {
                let mut resumed = pin!(Caller::resume(&context.peer, &mut request, required, pause, &round));
                tokio::select! {
                    biased;
                    () = uplink.stopping.cancelled() => {
                        round.cancel();
                        resumed.await.unwrap_or_else(|error| tracing::debug!(error = %error.message, "closing input round"));
                        Err(uplink.disconnected(Outage::Dropped, &context.ct).await)
                    }
                    result = &mut resumed => result,
                }
            };
            result.map(|()| request)
        };
        let finished = context.ct.child_token();
        let served = async {
            let round = async |request: ClientRequest, pause| match exchange(request.clone(), meta.clone()).await {
                Ok(ServerResult::InputRequiredResult(required)) => resume(request, required, pause).await.map_err(Err),
                answered => Err(answered),
            };
            match (caller.key.1.as_ref(), initialized, uplink.info.protocol_version.has_initialize()) {
                (Some(_), true, false) => stream::iter(PACING.build().map(Ok))
                    .try_fold(incoming, round)
                    .await
                    .err()
                    .unwrap_or_else(|| Err(refuse(ServiceError::InputRequiredRoundsExceeded { max_rounds: DEFAULT_MRTR_MAX_ROUNDS }))),
                _ => exchange(incoming, meta).await,
            }
        };
        let served = progress.relay(&context, served.inspect(|_| finished.cancel()));
        let (peer, stopping) = (&context.peer, &finished);
        let callbacks = OptionFuture::from(callbacks.map(async move |mut queued| {
            stream::poll_fn(|task| queued.poll_recv(task)).take_until(stopping.cancelled()).for_each_concurrent(None, |callback: Callback| callback.reply(peer, stopping)).await;
        }));
        Box::pin(join(served, callbacks)).await.0
    }
}

macro_rules! forward {
    (@optional $request:ident, $params:ident) => { $request { params: $params, ..Default::default() } };
    (@$build:ident $request:ident, $params:ident) => { $request::$build($params) };
    (@()) => { drop };
    (@$answer:ident) => { Into::into };
    (@result $result:ident) => { $result };
    (@result $result:ident complete) => {{
        let mut result = $result;
        result.result_type.get_or_insert(ResultType::COMPLETE);
        result
    }};
    ($($method:ident($params:ty) $build:ident $request:ident -> $answer:tt { $($variant:ident $($kind:ident)?),+ };)*) => {$(
        async fn $method(&self, request: $params, context: RequestContext<RoleServer>) -> Result<$answer, ErrorData> {
            match self.forward(ClientRequest::$request(forward!(@$build $request, request)), context).await? {
                $(ServerResult::$variant(result) => Ok(forward!(@result result $($kind)?)).map(forward!(@$answer)),)+
                _ => Err(refuse(ServiceError::UnexpectedResponse)),
            }
        }
    )*};
}

impl ServerHandler for Relay {
    forward! {
        complete(CompleteRequestParams) new CompleteRequest -> CompleteResult { CompleteResult complete };
        get_prompt(GetPromptRequestParams) new GetPromptRequest -> GetPromptResponse { GetPromptResult complete, InputRequiredResult };
        list_prompts(Option<PaginatedRequestParams>) optional ListPromptsRequest -> ListPromptsResult { ListPromptsResult complete };
        list_resources(Option<PaginatedRequestParams>) optional ListResourcesRequest -> ListResourcesResult { ListResourcesResult complete };
        list_resource_templates(Option<PaginatedRequestParams>) optional ListResourceTemplatesRequest -> ListResourceTemplatesResult { ListResourceTemplatesResult complete };
        read_resource(ReadResourceRequestParams) new ReadResourceRequest -> ReadResourceResponse { ReadResourceResult complete, InputRequiredResult };
        call_tool(CallToolRequestParams) new CallToolRequest -> CallToolResponse { CallToolResult complete, CreateTaskResult, InputRequiredResult };
        list_tools(Option<PaginatedRequestParams>) optional ListToolsRequest -> ListToolsResult { ListToolsResult complete };
        get_task(GetTaskParams) new GetTaskRequest -> GetTaskResult { GetTaskResult };
        update_task(UpdateTaskParams) new UpdateTaskRequest -> () { TaskAckResult, EmptyResult };
        cancel_task(CancelTaskParams) new CancelTaskRequest -> () { TaskAckResult, EmptyResult };
        list_skills(Option<PaginatedRequestParams>) optional ListSkillsRequest -> ListSkillsResult { ListSkillsResult complete };
        get_skill(GetSkillRequestParams) new GetSkillRequest -> GetSkillResult { GetSkillResult complete };
        read_resource_directory(ReadResourceDirectoryRequestParams) new ReadResourceDirectoryRequest -> ReadResourceDirectoryResult { ListResourcesResult complete };
        on_custom_request(CustomRequest) from CustomRequest -> CustomResult { CustomResult };
    }

    async fn initialize(&self, request: InitializeRequestParams, context: RequestContext<RoleServer>) -> Result<InitializeResult, ErrorData> {
        let initialize = async {
            self.reach(|held| held.serving().map(|_| ())).await?;
            let negotiated = self.negotiate_initialize(&request);
            context.peer.set_peer_info(request);
            negotiated
        };
        context.ct.run_until_cancelled(initialize).await.unwrap_or_else(|| Err(refuse(ServiceError::Cancelled { reason: None })))
    }

    async fn discover(&self, context: RequestContext<RoleServer>) -> Result<DiscoverResult, ErrorData> {
        let discover = async {
            self.reach(|held| held.serving().map(|_| ())).await?;
            Ok(DiscoverResult::from_server_info(self.supported_protocol_versions().into_owned(), self.get_info()))
        };
        context.ct.run_until_cancelled(discover).await.unwrap_or_else(|| Err(refuse(ServiceError::Cancelled { reason: None })))
    }

    fn get_info(&self) -> ServerConfig {
        self.state.borrow().last.as_ref().map_or_default(|(info, _)| {
            let server = info.server_info.clone().unwrap_or_else(|| rasm_mcp::implementation!());
            let mut config = ServerConfig::new(info.capabilities.clone()).with_server_info(server);
            config.capabilities.logging = None;
            config.instructions.clone_from(&info.instructions);
            config.meta.clone_from(&info.meta);
            config
        })
    }
}

impl Publisher for Relay {
    fn subscribe(&self, uri: &str) -> Result<impl Future<Output = ()> + Send + 'static, McpError> { Ok(self.follow(SubscriptionFilter::builder().resource_subscription(uri).build())) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

async fn ask(peer: &Peer<RoleServer>, request: ServerRequest, cancelled: impl Future<Output = ()>) -> Result<ClientResult, ServiceError> {
    let mut cancelled = pin!(cancelled);
    let opened = tokio::select! {
        biased;
        () = &mut cancelled => Err(ServiceError::Cancelled { reason: None }),
        opened = peer.send_cancellable_request(request, PeerRequestOptions::default()) => opened,
    }?;
    answer(opened, cancelled).await
}
