use core::future::ready;
use core::iter;
use core::pin::pin;
use std::borrow::Cow;
use std::collections::{BTreeMap, BTreeSet};
use std::path::PathBuf;
use std::sync::Arc;
use std::sync::nonpoison::Mutex;

use derive_where::derive_where;
use futures::future::{self, BoxFuture, Either};
use futures::{FutureExt as _, StreamExt as _, stream};
use itertools::Itertools as _;
use jsonschema::error::ValidationErrorKind;
use jsonschema::paths::Location;
use jsonschema::{ValidationError, validator_for};
use nonempty_collections::NEVec;
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use rmcp::handler::server::tool::{IntoCallToolResult as _, ToolCallContext, ToolRoute};
use rmcp::handler::server::tool_name_validation::validate_and_warn_tool_name;
use rmcp::model::{
    CallToolRequestMethod, CallToolRequestParams, CallToolResponse, CallToolResult, ContentBlock, CreateTaskResult, ElicitRequest, ElicitRequestParams, ElicitationAction, ElicitationSchema,
    InputRequest, InputRequiredResult, JsonObject,
};
use rmcp::schemars::SchemaGenerator;
use rmcp::service::{ElicitationSafe, RequestContext};
use rmcp::task_manager::{TaskContext, TaskExit, TaskOptions};
use rmcp::{ErrorData, RoleServer, ServiceError};
use serde::de::DeserializeOwned;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use tokio::sync::{mpsc, oneshot, watch};
use tokio::time;
use tokio_stream::wrappers::{UnboundedReceiverStream, WatchStream};
use tokio_util::sync::{CancellationToken, DropGuard};
use tokio_util::task::AbortOnDropHandle;
use url::Url;
use uuid::Uuid;
use validated::Validated;

use super::{Router, Server};
use crate::error::{Broken, internal};
use crate::{Handle, McpError, Progress, Report, Row};

// --- [TYPES] ---------------------------------------------------------------------------

pub(super) type Paused = BTreeMap<String, (Running, AbortOnDropHandle<()>)>;

type Undecoded = serde_path_to_error::Error<serde_json::Error>;

type Executions = Arc<Mutex<BTreeMap<usize, Execution>>>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const HANDLE: &str = "handle";

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Clone, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
struct Declared {
    #[serde(default, skip_serializing_if = "JsonObject::is_empty")]
    properties: JsonObject,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    required: Vec<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    one_of: Vec<Self>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    any_of: Vec<Self>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    all_of: Vec<Self>,
    #[serde(rename = "$ref", skip_serializing_if = "Option::is_none")]
    reference: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    description: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    additional_properties: Option<Value>,
    #[serde(skip_serializing_if = "Option::is_none")]
    unevaluated_properties: Option<Value>,
    #[serde(flatten)]
    rest: JsonObject,
}

#[derive(Clone, Deserialize, Serialize)]
struct Described {
    #[serde(skip_serializing_if = "Option::is_none")]
    description: Option<String>,
    #[serde(rename = "const", skip_serializing_if = "Option::is_none")]
    constant: Option<String>,
    #[serde(flatten)]
    rest: JsonObject,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct Tagged {
    #[serde(rename = "type")]
    kind: &'static str,
    one_of: Vec<Described>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct Alternatives {
    any_of: Vec<Value>,
}

#[derive(Clone)]
enum Role {
    Member,
    Tag,
    Alternative(Vec<String>),
}

struct Field {
    name: String,
    schema: Described,
    role: Role,
    tags: Vec<(String, String)>,
    required: bool,
    lead: Option<String>,
}

#[derive(Deserialize)]
struct Addressed {
    handle: Option<Handle>,
    #[serde(flatten)]
    arguments: JsonObject,
}

#[derive_where(Clone)]
#[derive_where(Default; S: Default)]
pub(super) struct Record<S> {
    state: watch::Sender<S>,
    executions: Executions,
}

struct Execution {
    tool: Cow<'static, str>,
    arguments: Option<JsonObject>,
    outcome: Option<Result<CallToolResponse, ErrorData>>,
}

impl Execution {
    fn row(&self) -> Row {
        let head = |state: &str| Row::new([state, "call", &self.tool]);
        match &self.outcome {
            None => head("running"),
            Some(Ok(CallToolResponse::Complete(returned))) => {
                let lines = returned.content.iter().filter_map(ContentBlock::as_text).flat_map(|text| text.text.lines()).map(|line| Row::new([line]));
                head("finished").facts((returned.is_error == Some(true)).then_some("failed")).rows(lines)
            }
            Some(Ok(_)) => head("finished"),
            Some(Err(error)) => head("failed").value(&error.message),
        }
    }
}

struct AwaitingInput {
    request: InputRequest,
    responder: oneshot::Sender<Value>,
}

pub(super) struct Running {
    call: BoxFuture<'static, Result<CallToolResponse, ErrorData>>,
    questions: mpsc::UnboundedReceiver<(String, AwaitingInput)>,
    pending: BTreeMap<String, AwaitingInput>,
    progress: Progress,
    execution: Execution,
    destructive: bool,
    released: DropGuard,
    executions: Executions,
    leading: BoxFuture<'static, Vec<Row>>,
}

// --- [SERVICES] ------------------------------------------------------------------------

#[derive(Clone, Debug)]
pub struct Elicitation {
    context: RequestContext<RoleServer>,
    asked: mpsc::UnboundedSender<(String, AwaitingInput)>,
}

impl Elicitation {
    pub async fn elicit<T>(&self, message: impl Into<String>) -> Result<T, McpError>
    where T: ElicitationSafe + DeserializeOwned {
        let requested_schema = ElicitationSchema::from_type::<T>().map_err(|source| McpError::Form { source })?;
        let content = self.ask(ElicitRequestParams::FormElicitationParams { meta: None, message: message.into(), requested_schema }).await?;
        let content = content.ok_or(McpError::Elicitation { action: ElicitationAction::Accept })?;
        serde_path_to_error::deserialize(&content).map_err(|source| McpError::Answer { data: content, source })
    }

    pub async fn elicit_url(&self, message: impl Into<String>, url: Url, elicitation_id: impl Into<String>) -> Result<(), McpError> {
        self.ask(ElicitRequestParams::UrlElicitationParams { meta: None, message: message.into(), url: url.into(), elicitation_id: elicitation_id.into() }).await.map(drop)
    }

    async fn ask(&self, params: ElicitRequestParams) -> Result<Option<Value>, McpError> {
        let supported = self.context.client_capabilities().and_then(|capabilities| capabilities.elicitation).is_some_and(|modes| match &params {
            ElicitRequestParams::FormElicitationParams { .. } => modes.form.is_some() || modes.url.is_none(),
            ElicitRequestParams::UrlElicitationParams { .. } => modes.url.is_some(),
            _ => false,
        });
        supported.ok_or(McpError::Unsupported)?;
        let result = if self.context.protocol_version().is_none_or(|version| version.has_initialize()) {
            self.context.peer.create_elicitation(params).await.map_err(|source| McpError::Service { source })?
        } else {
            let (responder, answered) = oneshot::channel();
            let awaiting = AwaitingInput { request: InputRequest::Elicitation(ElicitRequest::new(params)), responder };
            self.asked.send((Uuid::new_v4().to_string(), awaiting)).map_err(|mpsc::error::SendError(_)| McpError::Abandoned)?;
            let answer = answered.await.map_err(|oneshot::error::RecvError { .. }| McpError::Abandoned)?;
            serde_path_to_error::deserialize(&answer).map_err(|source| McpError::Answer { data: answer, source })?
        };
        match result.action {
            ElicitationAction::Accept => Ok(result.content),
            action => Err(McpError::Elicitation { action }),
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub async fn roots(context: &RequestContext<RoleServer>) -> Vec<PathBuf> {
    let declared = context.client_capabilities().and_then(|capabilities| capabilities.roots).is_some();
    let answered = if declared { context.peer.list_roots().await.map(|listed| listed.roots) } else { Ok(Vec::new()) };
    let listed = answered.inspect_err(|error| tracing::debug!({ EXCEPTION_MESSAGE } = %std::error::Report::new(error), "client roots unread")).into_iter().flatten();
    let parsed = listed.filter_map(|root| Url::parse(&root.uri).inspect_err(|error| tracing::debug!({ EXCEPTION_MESSAGE } = %std::error::Report::new(error), root.uri, "client root unparsed")).ok());
    parsed.filter_map(|url| url.to_file_path().ok()).collect()
}

pub(super) fn validated<A>(route: ToolRoute<A>) -> Validated<(Cow<'static, str>, ToolRoute<A>), McpError>
where A: Send + Sync + 'static {
    fn broken(error: ValidationError<'static>, nearest: &impl Fn(&str) -> Broken) -> Vec<(Location, Broken)> {
        let rank = |branch: &Vec<ValidationError<'static>>| (branch.iter().filter(|held| matches!(held.kind(), ValidationErrorKind::Constant { .. })).count(), branch.len());
        match error.kind() {
            ValidationErrorKind::AdditionalProperties { unexpected } | ValidationErrorKind::UnevaluatedProperties { unexpected } =>
                unexpected.iter().map(|key| (error.instance_path().join(key), nearest(key))).collect(),
            ValidationErrorKind::OneOfNotValid { context: _ } | ValidationErrorKind::AnyOf { context: _ } => match error.into_parts().kind {
                ValidationErrorKind::OneOfNotValid { context } | ValidationErrorKind::AnyOf { context } =>
                    context.into_iter().min_set_by_key(rank).into_iter().flatten().flat_map(|closest| broken(closest, nearest)).collect(),
                _ => Vec::new(),
            },
            _ => vec![(error.instance_path().clone(), Broken::Invalid(error))],
        }
    }
    fn gathered(node: &Declared, root: &Value) -> Result<(Vec<Field>, BTreeSet<String>), Undecoded> {
        let united = |branches: &[Declared]| {
            let read = branches.iter().map(|branch| gathered(branch, root).map(|held| (branch, held))).collect::<Result<Vec<_>, _>>()?;
            let alternatives = read.iter().map(|(_, (fields, _))| match fields {
                [only] => Some(only.name.clone()),
                [] | [_, _, ..] => None,
            });
            let alternatives = alternatives.collect::<Option<Vec<_>>>();
            let required = read.iter().map(|(_, (_, required))| required.clone()).reduce(|held, more| &held & &more).unwrap_or_default();
            let fields = read.into_iter().flat_map(|(branch, (fields, _))| {
                let tag = fields.iter().find_map(|field| Some((field.name.clone(), field.schema.constant.clone()?)));
                let alternatives = alternatives.clone();
                fields.into_iter().map(move |field| match (&tag, &alternatives) {
                    (Some((key, _)), _) if *key == field.name => Field { role: Role::Tag, lead: branch.description.clone(), ..field },
                    (Some(tag), _) => Field { tags: iter::chain(field.tags, [tag.clone()]).collect(), ..field },
                    (None, Some(names)) => Field { role: Role::Alternative(names.clone()), lead: branch.description.clone(), ..field },
                    (None, None) => field,
                })
            });
            Ok::<_, Undecoded>((fields.collect::<Vec<_>>(), required))
        };
        let own = node.properties.iter().map(|(name, schema)| {
            let required = node.required.contains(name);
            Ok(Field { name: name.clone(), schema: serde_path_to_error::deserialize(schema)?, role: Role::Member, tags: Vec::new(), required, lead: None })
        });
        let own = own.collect::<Result<Vec<_>, Undecoded>>()?;
        let referenced = node.reference.as_deref().and_then(|reference| root.pointer(reference.strip_prefix('#')?)).map(serde_path_to_error::deserialize::<_, Declared>).transpose()?;
        let parts = iter::chain(referenced.as_ref(), &node.all_of).map(|part| gathered(part, root));
        let unions = [&node.one_of, &node.any_of].into_iter().filter(|branches| !branches.is_empty()).map(|branches| united(branches));
        let (fields, required) = parts.chain(unions).collect::<Result<Vec<_>, _>>()?.into_iter().unzip::<_, _, Vec<_>, Vec<_>>();
        let required = required.into_iter().fold(node.required.iter().cloned().collect(), |held: BTreeSet<_>, more| &held | &more);
        Ok((own.into_iter().chain(fields.into_iter().flatten()).collect(), required))
    }
    let ToolRoute { call, mut attr, .. } = route;
    let handle = Value::from(SchemaGenerator::default().subschema_for::<Handle>());
    let root = Value::Object(JsonObject::clone(&attr.input_schema));
    let declared = serde_path_to_error::deserialize::<_, Declared>(&root)
        .and_then(|declared| {
            let (fields, required) = gathered(&declared, &root)?;
            let properties = iter::chain(merged(&fields)?, [(HANDLE.to_owned(), handle.clone())]).collect::<JsonObject>();
            let parameters = properties.keys().cloned().collect_vec();
            let exact = Declared {
                properties: iter::chain(declared.properties.clone(), [(HANDLE.to_owned(), handle)]).collect(),
                additional_properties: None,
                unevaluated_properties: Some(false.into()),
                ..declared.clone()
            };
            let advertised = Declared {
                properties,
                required: required.into_iter().collect(),
                one_of: Vec::new(),
                any_of: Vec::new(),
                all_of: Vec::new(),
                reference: None,
                additional_properties: Some(false.into()),
                unevaluated_properties: None,
                ..declared
            };
            attr.input_schema = Arc::new(serde_path_to_error::deserialize(serde_path_to_error::serialize(&advertised, serde_json::value::Serializer)?)?);
            Ok((parameters, serde_path_to_error::serialize(&exact, serde_json::value::Serializer)?))
        })
        .map_err(|source| McpError::Properties { tool: attr.name.clone(), source });
    let compiled = declared.and_then(|(parameters, exact)| validator_for(&exact).map(|validator| (parameters, validator)).map_err(|source| McpError::Schema { tool: attr.name.clone(), source }));
    let named = validate_and_warn_tool_name(&attr.name).ok_or_else(|| McpError::ToolName { tool: attr.name.clone() });
    Validated::from(compiled).map2(Validated::from(named), |(parameters, validator), ()| {
        let nearest = move |unexpected: &str| {
            let similarity = |name: &&String| strsim::normalized_damerau_levenshtein(unexpected, name);
            let listed = parameters.iter().any(|name| name == unexpected);
            let nearest = parameters.iter().k_largest_by(3, |left, right| similarity(left).total_cmp(&similarity(right))).join(", ");
            if listed { Broken::Excluded } else { Broken::Unexpected { nearest } }
        };
        let routed = ToolRoute::new_dyn(attr, move |context: ToolCallContext<'_, A>| {
            let arguments = Value::Object(context.arguments.clone().unwrap_or_default());
            let errors = validator.iter_errors(&arguments).map(ValidationError::to_owned).collect_vec();
            let unioned = errors.iter().filter(|error| matches!(error.kind(), ValidationErrorKind::OneOfNotValid { .. } | ValidationErrorKind::AnyOf { .. }));
            let unioned = unioned.map(|error| error.instance_path().clone()).collect_vec();
            let explained = errors.into_iter().filter(|error| !matches!(error.kind(), ValidationErrorKind::UnevaluatedProperties { .. }) || !unioned.contains(error.instance_path()));
            match NEVec::try_from_vec(explained.flat_map(|error| broken(error, &nearest)).collect()) {
                None => call(context),
                Some(violations) => ready(McpError::Arguments { tool: context.name, violations }.into_call_tool_result()).boxed(),
            }
        });
        (routed.attr.name.clone(), routed)
    })
}

fn merged(fields: &[Field]) -> Result<JsonObject, Undecoded> {
    let tagged = fields.iter().filter(|field| matches!(field.role, Role::Tag)).filter_map(|field| Some((field.name.as_str(), field.schema.constant.clone()?)));
    let tagged = tagged.into_grouping_map().collect::<BTreeSet<_>>();
    let merged = fields.iter().map(|field| &field.name).unique().map(|name| {
        let held = fields.iter().filter(|field| &field.name == name).collect_vec();
        let schema = if held.iter().all(|field| matches!(field.role, Role::Tag)) {
            let one_of = held.iter().map(|field| Described { description: field.lead.clone(), constant: field.schema.constant.clone(), rest: JsonObject::new() }).collect();
            serde_path_to_error::serialize(&Tagged { kind: "string", one_of }, serde_json::value::Serializer)?
        } else {
            let narrowed = held.iter().flat_map(|field| &field.tags).into_grouping_map_by(|(key, _)| key.as_str()).fold(BTreeSet::new(), |mut values, _, (_, value)| {
                values.insert(value.clone());
                values
            });
            let narrowed = narrowed.into_iter().filter(|(key, values)| tagged.get(key) != Some(values)).map(|(key, values)| format!("{key} {}", values.iter().join(", ")));
            let required = held.iter().all(|field| field.required && matches!(field.role, Role::Member)) && held.iter().any(|field| !field.tags.is_empty());
            let required = required.then(|| "required".to_owned());
            let alternatives = held.iter().find_map(|field| match &field.role {
                Role::Alternative(names) => Some(format!("one of {}", names.join(", "))),
                Role::Member | Role::Tag => None,
            });
            let stated = narrowed.chain(required).chain(alternatives).collect_vec();
            let schemas = held.iter().map(|field| {
                let description = iter::chain((!stated.is_empty()).then(|| stated.join("; ")), field.schema.description.clone().or_else(|| field.lead.clone())).join(": ");
                serde_path_to_error::serialize(&Described { description: (!description.is_empty()).then_some(description), ..field.schema.clone() }, serde_json::value::Serializer)
            });
            match <[Value; 1]>::try_from(schemas.process_results(|schemas| schemas.unique().collect_vec())?) {
                Ok([only]) => only,
                Err(any_of) => serde_path_to_error::serialize(&Alternatives { any_of }, serde_json::value::Serializer)?,
            }
        };
        Ok((name.clone(), schema))
    });
    merged.collect()
}

pub(super) async fn call<A>(server: &Router<A>, mut request: CallToolRequestParams, context: RequestContext<RoleServer>) -> Result<CallToolResponse, ErrorData>
where A: Server {
    fn deliver(key: &str, responder: oneshot::Sender<Value>, answer: Value) {
        responder.send(answer).unwrap_or_else(|unawaited| tracing::debug!(question = key, %unawaited, "question no longer awaits its answer"));
    }
    async fn led(executions: &Executions, leading: BoxFuture<'static, Vec<Row>>, mut result: CallToolResult) -> CallToolResult {
        let listed = executions.with_mut(|rows| {
            let finished = rows.extract_if(.., |_, held| held.outcome.is_some()).map(|(_, held)| held.row()).collect_vec();
            iter::chain(finished, rows.values().map(Execution::row)).collect_vec()
        });
        let leading = iter::chain(leading.await, listed).collect::<Report>();
        result.content = iter::chain((!leading.rows.is_empty()).then(|| ContentBlock::text(leading.text())), result.content).collect();
        result
    }
    async fn tasked(running: Running, task: TaskContext, halted: CancellationToken) -> Result<CallToolResult, TaskExit> {
        let Running { mut call, questions, pending, progress, execution: _, destructive, released, executions, leading } = running;
        let asked = stream::iter(pending).chain(UnboundedReceiverStream::new(questions)).map(Either::Left);
        let reported = WatchStream::new(progress.0.subscribe()).filter_map(|latest| ready(latest.and_then(|held| held.message))).map(Either::Right);
        let side = stream::select(asked, reported).for_each_concurrent(None, |item| {
            let task = task.clone();
            async move {
                match item {
                    Either::Left((key, AwaitingInput { request, responder })) =>
                        task.request_input(key.clone(), request).await.map_or_else(|exit| tracing::debug!(?exit, "task input ended unanswered"), |answer| deliver(&key, responder, answer)),
                    Either::Right(message) => task.set_status_message(message),
                }
            }
        });
        let settled = async {
            let completed = tokio::select! {
                biased;
                completed = &mut call => completed,
                Some(()) | None = halted.run_until_cancelled(task.cancelled()) => {
                    drop(released);
                    if destructive { call.await } else { return Err(TaskExit::Cancelled) }
                }
            };
            match completed? {
                CallToolResponse::Complete(result) => Ok(led(&executions, leading, result).await),
                _ => Err(TaskExit::Error(internal(ServiceError::UnexpectedResponse))),
            }
        };
        match future::select(pin!(settled), pin!(side)).await {
            Either::Left((settled, _)) => settled,
            Either::Right(((), settled)) => settled.await,
        }
    }
    async fn recorded(executions: &Executions, execution: Execution, call: BoxFuture<'static, Result<CallToolResponse, ErrorData>>) {
        let key = executions.with_mut(|rows| {
            let key = rows.last_key_value().map_or_default(|(last, _)| last.saturating_add(1));
            rows.insert(key, execution);
            key
        });
        let outcome = Some(call.await);
        executions.with_mut(|rows| {
            rows.entry(key).and_modify(|held| held.outcome = outcome);
        });
    }
    let tools = server.routers.tools.load_full().ok_or_else(ErrorData::method_not_found::<CallToolRequestMethod>)?;
    let addressed = request.arguments.take().map(|arguments| serde_path_to_error::deserialize::<_, Addressed>(Value::Object(arguments)));
    let given = match addressed {
        Some(Ok(Addressed { handle, arguments })) => {
            request.arguments = Some(arguments);
            Ok(handle)
        }
        Some(Err(source)) => Err(McpError::HandleArgument { source }),
        None => Ok(None),
    };
    let resumed = server.paused.with_mut(|waiting| {
        let retried = |_: &String, (held, _): &mut (Running, AbortOnDropHandle<()>)| (&held.execution.tool, &held.execution.arguments) == (&request.name, &request.arguments);
        request.request_state.as_ref().map(|state| waiting.extract_if(state..=state, retried).next().map(|(_, (held, _))| held).ok_or(McpError::RequestState)).transpose()
    })?;
    let mut running = if let Some(mut held) = resumed {
        request
            .input_responses
            .into_iter()
            .flatten()
            .filter_map(|(key, answer)| held.pending.remove(&key).map(|AwaitingInput { request: _, responder }| (key, responder, answer)))
            .for_each(|(key, responder, answer)| deliver(&key, responder, answer));
        held
    } else {
        let connection = context.extensions.get::<Handle>().copied().filter(|_| context.protocol_version().is_none_or(|version| version.has_initialize()));
        let resolved = given.and_then(|given| {
            if let Some(handle) = given {
                server.records.get(&handle).map(|record| (handle, record, None)).ok_or(McpError::Handle { handle })
            } else {
                let handle = connection.unwrap_or_else(|| Handle(Uuid::new_v4()));
                Ok((handle, server.records.get_with(handle, Record::default), connection.is_none().then(|| Row::new([HANDLE]).value(handle).facts(["pass it on later calls"]))))
            }
        });
        let (handle, Record { state, executions }, minted): (Handle, Record<A::State>, Option<Row>) = match resolved {
            Ok(resolved) => resolved,
            Err(refused) => return refused.into_call_tool_result(),
        };
        let destructive = tools.get(&request.name).is_some_and(|tool| tool.annotations.as_ref().is_none_or(|hints| hints.read_only_hint != Some(true) && hints.is_destructive()));
        let execution = Execution { tool: request.name.clone(), arguments: request.arguments.clone(), outcome: None };
        let (progress, (asked, questions), mut called) = (Progress::default(), mpsc::unbounded_channel(), context.clone());
        called.ct = CancellationToken::new();
        called.extensions.insert(progress.clone());
        called.extensions.insert(handle);
        called.extensions.insert(state.clone());
        called.extensions.insert(Elicitation { context: called.clone(), asked });
        let (app, noticing, released) = (server.app.clone(), server.app.clone(), called.ct.clone().drop_guard());
        let leading = async move { iter::chain(minted, noticing.notices(&state).await).collect_vec() }.boxed();
        let call = async move { tools.call(ToolCallContext::new(&app, request, called)).await };
        Running { call: call.boxed(), questions, pending: BTreeMap::new(), progress, execution, destructive, released, executions, leading }
    };
    let pause = |paused: Running| {
        let state = Uuid::new_v4().to_string();
        let required = InputRequiredResult::new(Some(paused.pending.iter().map(|(key, AwaitingInput { request: input, responder: _ })| (key.clone(), input.clone())).collect()), Some(state.clone()));
        let (calls, expiring) = (Arc::clone(&server.paused), state.clone());
        let expiry = AbortOnDropHandle::new(server.tracker.spawn(time::sleep(server.retention).map(move |()| drop(calls.with_mut(|held| held.remove(&expiring))))));
        drop(server.paused.with_mut(|waiting| waiting.insert(state, (paused, expiry))));
        CallToolResponse::from(required)
    };
    if context.client_capabilities().is_some_and(|capabilities| capabilities.supports_tasks()) && server.info.capabilities.supports_tasks() {
        let options = TaskOptions::default().with_ttl_ms((!running.destructive).then(|| server.retention.as_millis().saturating_cast::<u64>()));
        Ok(CreateTaskResult::new(server.tasks.spawn(options, |task| server.tracker.track_future(tasked(running, task, server.halted.clone())).boxed())).into())
    } else if running.pending.is_empty() {
        let mut asked = Vec::new();
        tokio::select! {
            biased;
            1.. = running.questions.recv_many(&mut asked, usize::MAX) => {
                running.pending.extend(asked);
                Ok(pause(running))
            }
            completed = running.progress.relay(&context, &mut running.call) => match completed? {
                CallToolResponse::Complete(result) => Ok(led(&running.executions, running.leading, result).await.into()),
                response => Ok(response),
            },
            () = context.ct.cancelled() => {
                drop(running.released);
                if running.destructive {
                    recorded(&running.executions, running.execution, running.call).await;
                }
                Err(internal(ServiceError::Cancelled { reason: None }))
            }
        }
    } else {
        Ok(pause(running))
    }
}
