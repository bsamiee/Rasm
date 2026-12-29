use core::future::ready;
use core::iter;
use std::borrow::Cow;
use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};
use std::sync::Arc;

use futures::future::{BoxFuture, Either, OptionFuture};
use futures::{FutureExt as _, StreamExt as _, TryFutureExt as _, stream};
use itertools::Itertools as _;
use jsonschema::error::ValidationErrorKind;
use jsonschema::paths::Location;
use jsonschema::{ValidationError, validator_for};
use nonempty_collections::NEVec;
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use rmcp::handler::server::tool::{IntoCallToolResult as _, ToolCallContext, ToolRoute, ToolRouter};
use rmcp::handler::server::tool_name_validation::validate_and_warn_tool_name;
use rmcp::model::{
    CallToolRequestMethod, CallToolRequestParams, CallToolResponse, CallToolResult, CreateTaskResult, ElicitRequest, ElicitRequestParams, ElicitationAction, ElicitationSchema, InputRequest,
    InputRequiredResult, JsonObject, object,
};
use rmcp::service::{ElicitationSafe, Peer, RequestContext};
use rmcp::task_manager::{TaskContext, TaskExit, TaskOptions};
use rmcp::{ErrorData, RoleServer, ServiceError};
use serde::de::DeserializeOwned;
use serde::{Deserialize, Deserializer, Serialize};
use serde_json::Value;
use tokio::sync::{mpsc, oneshot};
use tokio::time;
use tokio_stream::wrappers::UnboundedReceiverStream;
use tokio_util::sync::{CancellationToken, DropGuard};
use tokio_util::task::AbortOnDropHandle;
use tracing::Instrument as _;
use uuid::Uuid;
use validated::Validated;

use super::{Catalog, DeclarationError, Router, RouterError, Server, alternatives};
use crate::Progress;
use crate::errors::{ToolError, fail};

// --- [TYPES] ---------------------------------------------------------------------------

// --- [SCHEMAS]

#[derive(Clone, PartialEq, Eq, Hash, Deserialize, Serialize, derive_more::Display)]
#[serde(untagged)]
enum Constant {
    Text(String),
    Json(Value),
}

impl Constant {
    fn present<'de, D>(deserializer: D) -> Result<Option<Self>, D::Error>
    where D: Deserializer<'de> {
        Self::deserialize(deserializer).map(Some)
    }
}

#[derive(Clone, Default, PartialEq, Eq, Hash, Deserialize, Serialize)]
struct PropertySchema {
    #[serde(skip_serializing_if = "Option::is_none")]
    description: Option<String>,
    #[serde(rename = "const", default, deserialize_with = "Constant::present", skip_serializing_if = "Option::is_none")]
    constant: Option<Constant>,
    #[serde(flatten)]
    rest: JsonObject,
}

#[derive(Default, Deserialize, Serialize)]
#[serde(rename_all = "camelCase", default)]
struct Node<P> {
    #[serde(skip_serializing_if = "BTreeMap::is_empty")]
    properties: BTreeMap<String, P>,
    #[serde(skip_serializing_if = "BTreeSet::is_empty")]
    required: BTreeSet<String>,

    #[serde(skip_serializing)]
    one_of: Vec<Self>,
    #[serde(skip_serializing)]
    any_of: Vec<Self>,
    #[serde(skip_serializing)]
    all_of: Vec<Self>,

    #[serde(rename = "$defs", skip_serializing_if = "Option::is_none")]
    definitions: Option<JsonObject>,
    #[serde(skip_serializing)]
    description: Option<String>,

    #[serde(skip_serializing_if = "Option::is_none")]
    additional_properties: Option<Value>,
    #[serde(skip_serializing_if = "Option::is_none")]
    unevaluated_properties: Option<Value>,

    #[serde(flatten)]
    rest: JsonObject,
}

#[derive(Clone)]
struct Branch<'schema> {
    properties: BTreeMap<&'schema str, &'schema PropertySchema>,
    required: BTreeSet<&'schema str>,
    tags: BTreeMap<&'schema str, (&'schema Constant, Option<&'schema String>)>,
}

impl Branch<'_> {
    fn constant(&self, key: &str) -> Option<&Constant> { self.tags.get(key).map(|&(constant, _)| constant) }
}

#[derive(Default, Serialize)]
#[serde(rename_all = "camelCase")]
struct FlatSchema {
    #[serde(skip_serializing_if = "Vec::is_empty")]
    one_of: Vec<PropertySchema>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    any_of: Vec<PropertySchema>,
    #[serde(flatten)]
    schema: PropertySchema,
}

impl FlatSchema {
    fn new(name: &str, branches: &[Branch<'_>], cardinalities: &HashMap<&str, usize>) -> Self {
        let holding = branches.iter().filter_map(|branch| branch.properties.get(name).map(|&schema| (branch, schema))).collect_vec();
        let mut schemas = holding.iter().map(|&(_, schema)| schema).unique();
        let scope = holding
            .iter()
            .flat_map(|(branch, _)| branch.tags.keys().copied())
            .unique()
            .map(|key| (key, holding.iter().filter_map(|(branch, _)| branch.constant(key)).unique().collect_vec()))
            .filter(|(key, values)| Some(&values.len()) < cardinalities.get(key))
            .collect_vec();
        let required = (!scope.is_empty()
            && branches.iter().filter(|branch| scope.iter().all(|(key, values)| branch.constant(key).is_some_and(|value| values.contains(&value)))).all(|branch| branch.required.contains(name)))
        .then_some("required");
        let lead = Some(scope.iter().map(|(key, values)| format!("{key} {}", values.iter().format(", "))).chain(required.map(str::to_owned)).join("; ")).filter(|lead| !lead.is_empty());
        let described =
            schemas.clone().cloned().map(|schema| PropertySchema { description: iter::chain(lead.clone(), schema.description).reduce(|prefix, text| format!("{prefix}: {text}")), ..schema });
        match holding.iter().map(|(branch, _)| branch.tags.get(name)).collect::<Option<Vec<_>>>() {
            Some(tags) => Self {
                one_of: tags
                    .into_iter()
                    .unique()
                    .map(|&(constant, description)| PropertySchema { description: description.cloned(), constant: Some(constant.clone()), ..PropertySchema::default() })
                    .collect(),
                schema: schemas.next().map_or_default(|schema| PropertySchema { description: None, constant: None, rest: schema.rest.clone() }),
                ..Self::default()
            },
            None => described.unique().exactly_one().map_or_else(|rows| Self { any_of: rows.collect(), ..Self::default() }, |schema| Self { schema, ..Self::default() }),
        }
    }
}

#[derive(Debug, thiserror::Error)]
pub enum Violation {
    #[error("not a parameter{}", alternatives(nearest))]
    Unexpected { nearest: Vec<String> },
    #[error("taken with other arguments only")]
    Excluded,
    #[error(transparent)]
    Invalid(ValidationError<'static>),
}

// --- [CALLS]

struct Question {
    request: InputRequest,
    responder: oneshot::Sender<Value>,
}

#[derive(Clone, Debug)]
enum Input {
    Peer(Peer<RoleServer>),
    Response(mpsc::UnboundedSender<(String, Question)>),
}

#[derive(Clone, Debug)]
pub struct Elicitation(Option<Input>);

impl Elicitation {
    pub async fn elicit<T>(&self, message: impl Into<String>) -> Result<T, RouterError>
    where T: ElicitationSafe + DeserializeOwned {
        let requested_schema = ElicitationSchema::from_type::<T>().map_err(|source| RouterError::Form { source })?;
        let input = self.0.as_ref().ok_or(RouterError::Unsupported)?;
        let params = ElicitRequestParams::FormElicitationParams { meta: None, message: message.into(), requested_schema };
        let result = match input {
            Input::Peer(peer) => peer.create_elicitation(params).await.map_err(|source| RouterError::Service { source })?,
            Input::Response(asked) => {
                let (responder, answered) = oneshot::channel();
                let question = Question { request: InputRequest::Elicitation(ElicitRequest::new(params)), responder };
                asked.send((Uuid::new_v4().to_string(), question)).map_err(|mpsc::error::SendError(_)| RouterError::Abandoned)?;
                let answer = answered.await.map_err(|oneshot::error::RecvError { .. }| RouterError::Abandoned)?;
                serde_path_to_error::deserialize(&answer).map_err(|source| RouterError::Answer { data: answer, source })?
            }
        };
        let content = result.content.filter(|_| result.action == ElicitationAction::Accept).ok_or(RouterError::Elicitation { action: result.action })?;
        serde_path_to_error::deserialize(&content).map_err(|source| RouterError::Answer { data: content, source })
    }
}

pub(super) struct ToolCall {
    call: BoxFuture<'static, Result<CallToolResponse, ErrorData>>,
    tool: Cow<'static, str>,
    arguments: Option<JsonObject>,

    questions: mpsc::UnboundedReceiver<(String, Question)>,
    pending: BTreeMap<String, Question>,

    progress: Progress,
    destructive: bool,
    released: DropGuard,
}

impl ToolCall {
    fn start<A>(server: &Router<A>, tools: Arc<Catalog<ToolRouter<A>>>, request: CallToolRequestParams, context: &RequestContext<RoleServer>, destructive: bool) -> Self
    where A: Server {
        let progress = Progress::default();
        let (asked, questions) = mpsc::unbounded_channel();
        let mut called = context.clone();
        called.ct = CancellationToken::new();
        called.extensions.insert(progress.clone());
        let elicitation = context
            .client_capabilities()
            .and_then(|capabilities| capabilities.elicitation)
            .as_ref()
            .filter(|capability| capability.supports_form())
            .map(|_| context.protocol_version().filter(|version| !version.has_initialize()).map_or_else(|| Input::Peer(context.peer.clone()), |_| Input::Response(asked)));
        called.extensions.insert(Elicitation(elicitation));

        let released = called.ct.clone().drop_guard();
        let left = destructive.then(|| called.ct.clone());
        let app = server.app.clone();
        let tool = request.name.clone();
        let arguments = request.arguments.clone();
        let operation = async move { tools.router.call(ToolCallContext::new(&app, request, called)).await };
        let call = match left {
            None => operation.boxed(),
            Some(cancellation) => {
                let reported = operation.inspect(move |outcome| match outcome {
                    _ if !cancellation.is_cancelled() => (),
                    Ok(CallToolResponse::Complete(CallToolResult { is_error, .. })) => tracing::info!(failed = is_error.unwrap_or_default(), "destructive call finished after its caller left"),
                    Ok(response) => tracing::info!(?response, "destructive call ended after its caller left"),
                    Err(error) => tracing::info!({ EXCEPTION_MESSAGE } = %std::error::Report::new(error), "destructive call failed after its caller left"),
                });
                server.routers.tracker.spawn(reported.in_current_span()).map_err(fail).and_then(ready).boxed()
            }
        };
        Self { call, tool, arguments, questions, pending: BTreeMap::new(), progress, destructive, released }
    }

    fn pause<A>(mut self, server: &Router<A>, asked: Vec<(String, Question)>) -> InputRequiredResult
    where A: Server {
        self.pending.extend(asked);
        let state = Uuid::new_v4().to_string();
        let inputs = self.pending.iter().map(|(key, Question { request, .. })| (key.clone(), request.clone())).collect();
        let required = InputRequiredResult::new(Some(inputs), Some(state.clone()));
        let calls = Arc::downgrade(&server.paused);
        let expiring = state.clone();
        let expire = time::sleep(server.routers.settings.retention).map(move |()| drop(calls.upgrade().and_then(|calls| calls.with_mut(|held| held.remove(&expiring)))));
        drop(server.paused.with_mut(|waiting| {
            let timeout = AbortOnDropHandle::new(server.routers.tracker.spawn(expire));
            waiting.insert(state, (self, timeout))
        }));
        required
    }

    async fn tasked(self, task: TaskContext) -> Result<CallToolResult, TaskExit> {
        let Self { mut call, questions, pending, progress, destructive, released, .. } = self;
        let questioned = stream::iter(pending).chain(UnboundedReceiverStream::new(questions)).map(Either::Left);
        let reported = progress.messages().map(Either::Right);
        let side = stream::select(questioned, reported).for_each_concurrent(None, async |item| match item {
            Either::Left((key, Question { request: input, responder })) => deliver(&key, responder, task.request_input(key.clone(), input).await),
            Either::Right(message) => task.set_status_message(message),
        });

        let completed = tokio::select! {
            biased;
            () = task.cancelled() => {
                drop(released);
                destructive.ok_or(TaskExit::Cancelled)?;
                call.await
            }
            completed = &mut call => completed,
            () = side => call.await,
        };
        match completed? {
            CallToolResponse::Complete(result) => Ok(result),
            _ => Err(TaskExit::Error(fail(ServiceError::UnexpectedResponse))),
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn compile<A>(route: ToolRoute<A>, suggestions: usize) -> Validated<(Cow<'static, str>, ToolRoute<A>), DeclarationError>
where A: Send + Sync + 'static {
    fn branched(node: &mut Node<PropertySchema>) -> Vec<Branch<'_>> {
        let Node { properties, required, description, one_of, any_of, all_of, .. } = node;
        properties.values_mut().exactly_one().ok().filter(|schema| schema.description.is_none()).into_iter().for_each(|schema| schema.description.clone_from(description));
        let description = description.as_ref();
        let tags = properties.iter().filter_map(|(name, schema)| Some((name.as_str(), (schema.constant.as_ref()?, description)))).collect();
        let properties = properties.iter().map(|(name, schema)| (name.as_str(), schema)).collect();
        let required = required.iter().map(String::as_str).collect();
        let own = Branch { properties, required, tags };
        let unions = [one_of, any_of].into_iter().filter(|union| !union.is_empty()).map(|union| union.iter_mut().flat_map(branched).collect_vec());
        all_of.iter_mut().map(branched).chain(unions).fold(vec![own], |branches, factor| {
            branches
                .into_iter()
                .cartesian_product(factor)
                .map(|(held, part)| Branch {
                    properties: iter::chain(held.properties, part.properties).collect(),
                    required: &held.required | &part.required,
                    tags: iter::chain(held.tags, part.tags).collect(),
                })
                .collect()
        })
    }

    fn explained(error: ValidationError<'_>, parameters: &BTreeSet<String>, suggestions: usize) -> Vec<(Location, Violation)> {
        match error.kind() {
            ValidationErrorKind::AdditionalProperties { unexpected } | ValidationErrorKind::UnevaluatedProperties { unexpected } => unexpected
                .iter()
                .map(|key| {
                    let violation = match parameters.get(key) {
                        Some(_) => Violation::Excluded,
                        None => Violation::Unexpected { nearest: rank_nearest(key, parameters, suggestions) },
                    };
                    (error.instance_path().join(key), violation)
                })
                .collect(),
            ValidationErrorKind::OneOfNotValid { .. } | ValidationErrorKind::AnyOf { .. } => match error.into_parts().kind {
                ValidationErrorKind::OneOfNotValid { context } | ValidationErrorKind::AnyOf { context } => context,
                _ => Vec::new(),
            }
            .into_iter()
            .map(|branch| branch.into_iter().partition::<Vec<_>, _>(|held| matches!(held.kind(), ValidationErrorKind::Constant { .. })))
            .map(|(constants, rest)| match constants.len() {
                0 => ((0, rest.len()), rest),
                count => ((count, 0), constants),
            })
            .min_set_by_key(|&(rank, _)| rank)
            .into_iter()
            .flat_map(|(_, closest)| closest)
            .flat_map(|held| explained(held, parameters, suggestions))
            .collect(),
            _ => vec![(error.instance_path().clone(), Violation::Invalid(error.to_owned()))],
        }
    }

    let ToolRoute { call, mut attr, .. } = route;
    let declared = jsonschema::dereference(&Value::Object(JsonObject::clone(&attr.input_schema)))
        .map_err(|source| DeclarationError::Schema { tool: attr.name.clone(), source: source.into() })
        .map(|root| -> Result<_, serde_path_to_error::Error<serde_json::Error>> {
            let mut node = serde_path_to_error::deserialize::<_, Node<PropertySchema>>(&root)?;
            let branches = branched(&mut node);
            let cardinalities = branches.iter().flat_map(|branch| &branch.tags).map(|(&name, &(constant, _))| (name, constant)).unique().counts_by(|(key, _)| key);
            let parameters = branches.iter().flat_map(|branch| branch.properties.keys().copied()).unique().map(str::to_owned).collect::<BTreeSet<_>>();
            let properties = parameters.iter().map(|name| (name.clone(), FlatSchema::new(name, &branches, &cardinalities))).collect();
            let required = parameters.iter().filter(|name| branches.iter().all(|branch| branch.required.contains(name.as_str()))).cloned().collect();
            let bare = Node { properties, required, additional_properties: Some(false.into()), rest: node.rest, ..Node::default() };
            let advertised = serde_path_to_error::serialize(&bare, serde_json::value::Serializer)?;
            let advertised = match jsonschema::dereference(&advertised) {
                Err(circular) => {
                    tracing::debug!({ EXCEPTION_MESSAGE } = %std::error::Report::new(&circular), tool = %attr.name, "tool input keeps its definitions for circular references");
                    serde_path_to_error::serialize(&Node { definitions: node.definitions, ..bare }, serde_json::value::Serializer)?
                }
                Ok(_) => advertised,
            };
            Ok((parameters, object(advertised)))
        })
        .and_then(|advertised| advertised.map_err(|source| DeclarationError::Properties { tool: attr.name.clone(), source }));
    let keywords = attr.input_schema.iter().filter(|(keyword, _)| *keyword != "additionalProperties").map(|(keyword, value)| (keyword.clone(), value.clone()));
    let compiled = validator_for(&keywords.chain([("unevaluatedProperties".to_owned(), false.into())]).collect()).map_err(|source| DeclarationError::Schema { tool: attr.name.clone(), source });
    let named = validate_and_warn_tool_name(&attr.name).ok_or_else(|| DeclarationError::ToolName { tool: attr.name.clone() });

    Validated::from(declared).map3(Validated::from(compiled), Validated::from(named), |(parameters, advertised), validator, ()| {
        attr.input_schema = Arc::new(advertised);
        let routed = ToolRoute::new_dyn(attr, move |mut context: ToolCallContext<'_, A>| {
            let instance = context.arguments.take().map(Value::Object);
            let empty = Value::Object(JsonObject::new());
            let errors = validator.iter_errors(instance.as_ref().unwrap_or(&empty)).collect_vec();
            let unioned = errors
                .iter()
                .filter(|error| matches!(error.kind(), ValidationErrorKind::OneOfNotValid { .. } | ValidationErrorKind::AnyOf { .. }))
                .map(|error| error.instance_path().clone())
                .collect::<HashSet<_>>();
            let violations = errors
                .into_iter()
                .filter(|error| !matches!(error.kind(), ValidationErrorKind::UnevaluatedProperties { .. }) || !unioned.contains(error.instance_path()))
                .flat_map(|error| explained(error, &parameters, suggestions))
                .collect_vec();
            context.arguments = instance.map(object);
            match NEVec::try_from_vec(violations) {
                None => call(context),
                Some(violations) => ready(ToolError(RouterError::Arguments { tool: context.name, violations }).into_call_tool_result()).boxed(),
            }
        });
        (routed.attr.name.clone(), routed)
    })
}

pub(super) async fn call<A>(server: &Router<A>, request: CallToolRequestParams, context: RequestContext<RoleServer>) -> Result<CallToolResponse, ErrorData>
where A: Server {
    let settings = &server.routers.settings;
    let tools = server.routers.tools.load_full().ok_or_else(ErrorData::method_not_found::<CallToolRequestMethod>)?;
    let declared = tools.router.get(&request.name).ok_or_else(|| RouterError::ToolNotFound {
        tool: request.name.clone(),
        nearest: rank_nearest(&request.name, tools.router.map.keys().filter(|name| tools.router.has_route(name)), settings.suggestions),
    })?;
    let mut running = match &request.request_state {
        None => {
            let destructive = declared.annotations.as_ref().is_none_or(|hints| hints.read_only_hint != Some(true) && hints.is_destructive());
            ToolCall::start(server, tools, request, &context, destructive)
        }
        Some(state) => {
            let held = server.paused.with_mut(|waiting| waiting.extract_if(state..=state, |_, (held, _)| (&held.tool, &held.arguments) == (&request.name, &request.arguments)).next());
            let (_, (mut running, _)) = held.ok_or(RouterError::RequestState)?;
            let answered = request.input_responses.into_iter().flatten().filter_map(|(key, answer)| running.pending.remove(&key).map(|Question { responder, .. }| (key, responder, answer)));
            answered.for_each(|(key, responder, answer)| deliver(&key, responder, Ok(answer)));
            running
        }
    };

    let mut asked = Vec::new();
    let task_after = settings.task_after.filter(|_| running.pending.is_empty() && context.client_capabilities().is_some_and(|capabilities| capabilities.supports_tasks()));
    let progress = running.progress.clone();
    progress
        .relay(&context, settings.progress_grace, async {
            tokio::select! {
                biased;
                () = context.ct.cancelled() => Err(fail(ServiceError::Cancelled { reason: None })),
                Some(()) = OptionFuture::from(task_after.map(time::sleep)) => {
                    let options = TaskOptions::default().with_ttl_ms(settings.retention.as_millis().saturating_cast::<u64>());
                    Ok(CreateTaskResult::new(server.tasks.spawn(options, |task: TaskContext| server.routers.tracker.track_future(running.tasked(task)).in_current_span().boxed())).into())
                }
                None | Some(1..) = OptionFuture::from(running.pending.is_empty().then_some(running.questions.recv_many(&mut asked, usize::MAX))) => Ok(running.pause(server, asked).into()),
                completed = &mut running.call => completed,
            }
        })
        .await
}

fn deliver(key: &str, responder: oneshot::Sender<Value>, answer: Result<Value, TaskExit>) {
    match answer {
        Ok(answer) => responder.send(answer).unwrap_or_else(|unawaited| tracing::debug!(question = key, %unawaited, "question no longer awaits its answer")),
        Err(exit) => tracing::debug!(question = key, ?exit, "task input ended unanswered"),
    }
}

fn rank_nearest<'catalog, T>(given: &str, names: impl IntoIterator<Item = &'catalog T>, suggestions: usize) -> Vec<T>
where T: AsRef<str> + Clone + 'catalog {
    let similarity = |name: &T| strsim::normalized_damerau_levenshtein(given, name.as_ref());
    names.into_iter().map(|name| (similarity(name), name)).k_largest_by(suggestions, |(left, _), (right, _)| left.total_cmp(right)).map(|(_, name)| name.clone()).collect()
}
