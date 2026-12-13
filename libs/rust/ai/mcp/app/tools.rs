use core::future::ready;
use core::pin::pin;
use core::{iter, mem};
use std::borrow::Cow;
use std::collections::{BTreeMap, BTreeSet};
use std::sync::{Arc, OnceLock};

use futures::future::{self, BoxFuture, Either, OptionFuture};
use futures::{FutureExt as _, StreamExt as _, TryFutureExt as _, stream};
use itertools::Itertools as _;
use jsonschema::error::ValidationErrorKind;
use jsonschema::paths::Location;
use jsonschema::{ValidationError, validator_for};
use nonempty_collections::NEVec;
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use rmcp::handler::server::tool::{IntoCallToolResult as _, ToolCallContext, ToolRoute};
use rmcp::handler::server::tool_name_validation::validate_and_warn_tool_name;
use rmcp::model::{
    CallToolRequestMethod, CallToolRequestParams, CallToolResponse, CallToolResult,
    CreateTaskResult, ElicitRequest, ElicitRequestParams, ElicitationAction, ElicitationSchema,
    InputRequest, InputRequiredResult, JsonObject,
};
use rmcp::service::{ElicitationSafe, RequestContext};
use rmcp::task_manager::{TaskContext, TaskExit, TaskOptions};
use rmcp::{ErrorData, RoleServer, ServiceError};
use serde::de::DeserializeOwned;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use tokio::sync::{mpsc, oneshot};
use tokio::time;
use tokio_stream::wrappers::{UnboundedReceiverStream, WatchStream};
use tokio_util::sync::{CancellationToken, DropGuard};
use tokio_util::task::AbortOnDropHandle;
use tracing::Instrument as _;
use uuid::Uuid;
use validated::Validated;

use super::{DeclarationError, Router, RouterError, Server};
use crate::error::fail;
use crate::{Progress, ToolError};

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Clone, Default, PartialEq, Eq, Hash, Deserialize, Serialize)]
struct PropertySchema {
    #[serde(skip_serializing_if = "Option::is_none")]
    description: Option<String>,
    #[serde(rename = "const", skip_serializing_if = "Option::is_none")]
    constant: Option<String>,
    #[serde(flatten)]
    rest: JsonObject,
}

#[derive(Clone, Default)]
struct Branch {
    properties: BTreeMap<String, PropertySchema>,
    required: BTreeSet<String>,
    tags: BTreeMap<String, PropertySchema>,
}

impl Branch {
    fn constant(&self, key: &str) -> Option<&String> {
        self.tags.get(key)?.constant.as_ref()
    }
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
    fn of(name: &str, branches: &[Branch]) -> Self {
        let every = branches.iter().collect_vec();
        let holding = branches
            .iter()
            .filter(|branch| branch.properties.contains_key(name))
            .collect_vec();
        let schemas = || {
            holding
                .iter()
                .filter_map(|branch| branch.properties.get(name))
                .unique()
        };
        let valued = |key: &String, chosen: &[&Branch]| {
            chosen
                .iter()
                .filter_map(|branch| branch.constant(key))
                .unique()
                .cloned()
                .collect_vec()
        };
        holding
            .iter()
            .map(|branch| branch.tags.get(name))
            .collect::<Option<Vec<_>>>()
            .map_or_else(
                || {
                    let scope = holding
                        .iter()
                        .flat_map(|branch| branch.tags.keys())
                        .unique()
                        .map(|key| (key, valued(key, &holding)))
                        .filter(|(key, held)| held.len() < valued(key, &every).len())
                        .collect_vec();
                    let within = |branch: &&&Branch| {
                        scope.iter().all(|(key, held)| {
                            branch
                                .constant(key)
                                .is_some_and(|value| held.contains(value))
                        })
                    };
                    let required = (!scope.is_empty()
                        && every
                            .iter()
                            .filter(within)
                            .all(|branch| branch.required.contains(name)))
                    .then_some("required");
                    let stated = scope
                        .iter()
                        .map(|(key, held)| format!("{key} {}", held.iter().format(", ")))
                        .chain(required.map(str::to_owned))
                        .join("; ");
                    let lead = Some(stated).filter(|text| !text.is_empty());
                    let described = schemas().map(|schema| PropertySchema {
                        description: iter::chain(lead.clone(), schema.description.clone())
                            .reduce(|prefix, text| format!("{prefix}: {text}")),
                        ..schema.clone()
                    });
                    match &described.unique().collect_vec() {
                        [only] => Self {
                            schema: only.clone(),
                            ..Self::default()
                        },
                        any_of => Self {
                            any_of: any_of.clone(),
                            ..Self::default()
                        },
                    }
                },
                |tags| {
                    let base = schemas()
                        .map(|schema| PropertySchema {
                            description: None,
                            constant: None,
                            ..schema.clone()
                        })
                        .next()
                        .unwrap_or_default();
                    Self {
                        one_of: tags.into_iter().unique().cloned().collect(),
                        schema: base,
                        ..Self::default()
                    }
                },
            )
    }
}

#[derive(Clone, Default, Deserialize, Serialize)]
#[serde(rename_all = "camelCase", default)]
struct Node {
    #[serde(skip_serializing_if = "JsonObject::is_empty")]
    properties: JsonObject,
    #[serde(skip_serializing_if = "BTreeSet::is_empty")]
    required: BTreeSet<String>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    one_of: Vec<Self> = Vec::new(),
    #[serde(skip_serializing_if = "Vec::is_empty")]
    any_of: Vec<Self> = Vec::new(),
    #[serde(skip_serializing_if = "Vec::is_empty")]
    all_of: Vec<Self> = Vec::new(),
    #[serde(rename = "$defs", skip_serializing_if = "Option::is_none")]
    definitions: Option<JsonObject> = None,
    #[serde(skip_serializing_if = "Option::is_none")]
    description: Option<String> = None,
    #[serde(skip_serializing_if = "Option::is_none")]
    additional_properties: Option<Value>,
    #[serde(skip_serializing_if = "Option::is_none")]
    unevaluated_properties: Option<Value> = None,
    #[serde(flatten)]
    rest: JsonObject,
}

impl Node {
    fn branches(&self) -> Result<Vec<Branch>, serde_path_to_error::Error<serde_json::Error>> {
        let inherited = self
            .description
            .clone()
            .filter(|_| self.properties.len() == 1);
        let decoded = self.properties.iter().map(|(name, declared)| {
            serde_path_to_error::deserialize::<_, PropertySchema>(declared).map(|schema| {
                (
                    name.clone(),
                    PropertySchema {
                        description: schema.description.or_else(|| inherited.clone()),
                        ..schema
                    },
                )
            })
        });
        let properties = decoded.collect::<Result<BTreeMap<_, _>, _>>()?;
        let tags = properties.iter().filter_map(|(name, schema)| {
            Some((
                name.clone(),
                PropertySchema {
                    description: self.description.clone(),
                    constant: Some(schema.constant.clone()?),
                    rest: JsonObject::new(),
                },
            ))
        });
        let tags = tags.collect();
        let own = Branch {
            properties,
            required: self.required.clone(),
            tags,
        };
        let unions = [&self.one_of, &self.any_of]
            .into_iter()
            .filter(|union| !union.is_empty())
            .map(|union| union.iter().map(Self::branches).flatten_ok().collect());
        let parts = self.all_of.iter().map(Self::branches);
        let factors = iter::once(Ok(vec![own]))
            .chain(parts)
            .chain(unions)
            .collect::<Result<Vec<Vec<_>>, _>>()?;
        let combined = factors.into_iter().multi_cartesian_product().map(|chosen| {
            chosen
                .into_iter()
                .fold(Branch::default(), |held, part| Branch {
                    properties: iter::chain(held.properties, part.properties).collect(),
                    required: &held.required | &part.required,
                    tags: iter::chain(held.tags, part.tags).collect(),
                })
        });
        Ok(combined.collect())
    }
}

struct Declared {
    parameters: BTreeSet<String>,
    advertised: JsonObject,
}

impl Declared {
    fn of(root: &Value, tool: &str) -> Result<Self, serde_path_to_error::Error<serde_json::Error>> {
        let node = serde_path_to_error::deserialize::<_, Node>(root)?;
        let branches = node.branches()?;
        let described = branches
            .iter()
            .flat_map(|branch| branch.properties.keys())
            .unique()
            .map(|name| {
                serde_path_to_error::serialize(
                    &FlatSchema::of(name, &branches),
                    serde_json::value::Serializer,
                )
                .map(|schema| (name.clone(), schema))
            });
        let properties = described.collect::<Result<JsonObject, _>>()?;
        let required = properties
            .keys()
            .filter(|name| {
                branches
                    .iter()
                    .all(|branch| branch.required.contains(*name))
            })
            .cloned()
            .collect();
        let parameters = properties.keys().cloned().collect();
        let bare = Node {
            properties,
            required,
            additional_properties: Some(false.into()),
            rest: node.rest,
            ..
        };
        let definitions = jsonschema::dereference(&serde_path_to_error::serialize(&bare, serde_json::value::Serializer)?).map_or_else(
            |circular| {
                tracing::debug!({ EXCEPTION_MESSAGE } = %std::error::Report::new(&circular), tool, "tool input keeps its definitions for circular references");
                node.definitions
            },
            |_| None,
        );
        let advertised = serde_path_to_error::deserialize(serde_path_to_error::serialize(
            &Node {
                definitions,
                ..bare
            },
            serde_json::value::Serializer,
        )?)?;
        Ok(Self {
            parameters,
            advertised,
        })
    }
}

struct Question {
    request: InputRequest,
    responder: oneshot::Sender<Value>,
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

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
pub enum Violation {
    #[error("not a parameter, nearest {}", nearest.iter().format(", "))]
    Unexpected { nearest: Vec<String> },
    #[error("taken with other arguments only")]
    Excluded,
    #[error(transparent)]
    Invalid(ValidationError<'static>),
}

// --- [SERVICES] ------------------------------------------------------------------------

#[derive(Clone, Debug)]
pub struct Elicitation {
    context: RequestContext<RoleServer>,
    asked: Option<mpsc::UnboundedSender<(String, Question)>>,
}

impl Elicitation {
    pub async fn elicit<T>(&self, message: impl Into<String>) -> Result<T, RouterError>
    where
        T: ElicitationSafe + DeserializeOwned,
    {
        let requested_schema =
            ElicitationSchema::from_type::<T>().map_err(|source| RouterError::Form { source })?;
        let supported = self
            .context
            .client_capabilities()
            .and_then(|capabilities| capabilities.elicitation)
            .is_some_and(|modes| modes.form.is_some() || modes.url.is_none());
        supported.ok_or(RouterError::Unsupported)?;
        let params = ElicitRequestParams::FormElicitationParams {
            meta: None,
            message: message.into(),
            requested_schema,
        };
        let result = match &self.asked {
            None => self
                .context
                .peer
                .create_elicitation(params)
                .await
                .map_err(|source| RouterError::Service { source })?,
            Some(asked) => {
                let (responder, answered) = oneshot::channel();
                let question = Question {
                    request: InputRequest::Elicitation(ElicitRequest::new(params)),
                    responder,
                };
                asked
                    .send((Uuid::new_v4().to_string(), question))
                    .map_err(|mpsc::error::SendError(_)| RouterError::Abandoned)?;
                let answer = answered
                    .await
                    .map_err(|oneshot::error::RecvError { .. }| RouterError::Abandoned)?;
                serde_path_to_error::deserialize(&answer).map_err(|source| RouterError::Answer {
                    data: answer,
                    source,
                })?
            }
        };
        let content = result
            .content
            .filter(|_| result.action == ElicitationAction::Accept)
            .ok_or(RouterError::Elicitation {
                action: result.action,
            })?;
        serde_path_to_error::deserialize(&content).map_err(|source| RouterError::Answer {
            data: content,
            source,
        })
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn compile<A>(
    route: ToolRoute<A>,
) -> Validated<(Cow<'static, str>, ToolRoute<A>), DeclarationError>
where
    A: Send + Sync + 'static,
{
    fn explain(
        error: ValidationError<'_>,
        nearest: &impl Fn(&str) -> Violation,
    ) -> Vec<(Location, Violation)> {
        match error.kind() {
            ValidationErrorKind::AdditionalProperties { unexpected }
            | ValidationErrorKind::UnevaluatedProperties { unexpected } => unexpected
                .iter()
                .map(|key| (error.instance_path().join(key), nearest(key)))
                .collect(),
            ValidationErrorKind::OneOfNotValid { .. } | ValidationErrorKind::AnyOf { .. } => {
                match error.into_parts().kind {
                    ValidationErrorKind::OneOfNotValid { context }
                    | ValidationErrorKind::AnyOf { context } => {
                        let parted = context.into_iter().map(|branch| {
                            branch.into_iter().partition::<Vec<_>, _>(|held| {
                                matches!(held.kind(), ValidationErrorKind::Constant { .. })
                            })
                        });
                        let closest = parted.min_set_by_key(|(constants, rest)| match constants {
                            [] => (0, rest.len()),
                            [_, ..] => (constants.len(), 0),
                        });
                        closest
                            .into_iter()
                            .flat_map(|(constants, rest)| match &constants {
                                [] => rest,
                                [_, ..] => constants,
                            })
                            .flat_map(|held| explain(held, nearest))
                            .collect()
                    }
                    _ => Vec::new(),
                }
            }
            _ => vec![(
                error.instance_path().clone(),
                Violation::Invalid(error.to_owned()),
            )],
        }
    }
    let ToolRoute { call, mut attr, .. } = route;
    let root = jsonschema::dereference(&Value::Object(JsonObject::clone(&attr.input_schema)))
        .map_err(|source| DeclarationError::Schema {
            tool: attr.name.clone(),
            source: source.into(),
        });
    let declared = root.and_then(|root| {
        Declared::of(&root, &attr.name).map_err(|source| DeclarationError::Properties {
            tool: attr.name.clone(),
            source,
        })
    });
    let named = validate_and_warn_tool_name(&attr.name).ok_or_else(|| DeclarationError::ToolName {
        tool: attr.name.clone(),
    });
    Validated::from(declared).map2(
        Validated::from(named),
        |Declared {
             parameters,
             advertised,
         },
         ()| {
            let (schema, compiled) = (
                mem::replace(&mut attr.input_schema, Arc::new(advertised)),
                OnceLock::new(),
            );
            let compile = move || {
                let keywords = schema
                    .iter()
                    .filter(|(keyword, _)| *keyword != "additionalProperties")
                    .map(|(keyword, value)| (keyword.clone(), value.clone()));
                validator_for(
                    &keywords
                        .chain([("unevaluatedProperties".to_owned(), false.into())])
                        .collect(),
                )
            };
            let nearest = move |unexpected: &str| {
                parameters.get(unexpected).map_or_else(
                    || Violation::Unexpected {
                        nearest: rank_nearest(unexpected, parameters.iter().cloned()),
                    },
                    |_| Violation::Excluded,
                )
            };
            let routed =
                ToolRoute::new_dyn(
                    attr,
                    move |mut context: ToolCallContext<'_, A>| match compiled
                        .get_or_try_init(&compile)
                    {
                        Err(source) => ready(
                            ToolError(RouterError::Declarations {
                                errors: NEVec::new(DeclarationError::Schema {
                                    tool: context.name,
                                    source,
                                }),
                            })
                            .into_call_tool_result(),
                        )
                        .boxed(),
                        Ok(validator) => {
                            let mut arguments = context.arguments.take().map(Value::Object);
                            let empty = Value::Object(JsonObject::new());
                            let errors = validator
                                .iter_errors(arguments.as_ref().unwrap_or(&empty))
                                .collect_vec();
                            let unioned = errors.iter().filter(|error| {
                                matches!(
                                    error.kind(),
                                    ValidationErrorKind::OneOfNotValid { .. }
                                        | ValidationErrorKind::AnyOf { .. }
                                )
                            });
                            let unioned = unioned
                                .map(|error| error.instance_path().clone())
                                .collect_vec();
                            let explained = errors.into_iter().filter(|error| {
                                !matches!(
                                    error.kind(),
                                    ValidationErrorKind::UnevaluatedProperties { .. }
                                ) || !unioned.contains(error.instance_path())
                            });
                            match NEVec::try_from_vec(
                                explained
                                    .flat_map(|error| explain(error, &nearest))
                                    .collect(),
                            ) {
                                None => {
                                    context.arguments = arguments
                                        .as_mut()
                                        .and_then(Value::as_object_mut)
                                        .map(mem::take);
                                    call(context)
                                }
                                Some(violations) => ready(
                                    ToolError(RouterError::Arguments {
                                        tool: context.name,
                                        violations,
                                    })
                                    .into_call_tool_result(),
                                )
                                .boxed(),
                            }
                        }
                    },
                );
            (routed.attr.name.clone(), routed)
        },
    )
}

pub(super) async fn call<A>(
    server: &Router<A>,
    request: CallToolRequestParams,
    context: RequestContext<RoleServer>,
) -> Result<CallToolResponse, ErrorData>
where
    A: Server,
{
    let tools = server
        .routers
        .tools
        .load_full()
        .ok_or_else(ErrorData::method_not_found::<CallToolRequestMethod>)?;
    let declared = tools
        .get(&request.name)
        .ok_or_else(|| RouterError::ToolNotFound {
            tool: request.name.clone(),
            nearest: rank_nearest(
                &request.name,
                tools
                    .map
                    .keys()
                    .filter(|name| tools.has_route(name))
                    .cloned(),
            ),
        })?;
    let destructive = declared
        .annotations
        .as_ref()
        .is_none_or(|hints| hints.read_only_hint != Some(true) && hints.is_destructive());
    let resumed = request.request_state.as_ref().map(|state| {
        let held = server.paused.with_mut(|waiting| {
            waiting
                .extract_if(state..=state, |_, (held, _)| {
                    (&held.tool, &held.arguments) == (&request.name, &request.arguments)
                })
                .next()
        });
        held.map(|(_, (held, _))| held)
            .ok_or(RouterError::RequestState)
    });
    #[expect(
        clippy::single_match_else,
        reason = "both arms move the request, so neither can sit in a combinator closure beside the other"
    )]
    let mut running = match resumed.transpose()? {
        Some(mut held) => {
            let answered =
                request
                    .input_responses
                    .into_iter()
                    .flatten()
                    .filter_map(|(key, answer)| {
                        held.pending
                            .remove(&key)
                            .map(|Question { responder, .. }| (key, responder, answer))
                    });
            answered.for_each(|(key, responder, answer)| deliver(&key, responder, Ok(answer)));
            held
        }
        None => {
            let (progress, (asked, questions), mut called) = (
                Progress::default(),
                mpsc::unbounded_channel(),
                context.clone(),
            );
            called.ct = CancellationToken::new();
            called.extensions.insert(progress.clone());
            called.extensions.insert(Elicitation {
                context: called.clone(),
                asked: (!crate::uses_legacy_lifecycle(&context)).then_some(asked),
            });
            let (app, released, left, tool, arguments) = (
                server.app.clone(),
                called.ct.clone().drop_guard(),
                called.ct.clone(),
                request.name.clone(),
                request.arguments.clone(),
            );
            let call = async move {
                tools
                    .call(ToolCallContext::new(&app, request, called))
                    .await
            };
            let reported = |outcome: &Result<CallToolResponse, ErrorData>| match outcome {
                Ok(CallToolResponse::Complete(CallToolResult { is_error, .. })) => tracing::info!(
                    failed = is_error.unwrap_or_default(),
                    "destructive call finished after its caller left"
                ),
                Ok(response) => {
                    tracing::info!(?response, "destructive call ended after its caller left")
                }
                Err(error) => {
                    tracing::info!({ EXCEPTION_MESSAGE } = %std::error::Report::new(error), "destructive call failed after its caller left")
                }
            };
            let call = match destructive.then_some(left) {
                Some(left) => {
                    let finished = async move {
                        let outcome = call.await;
                        left.is_cancelled().then(|| reported(&outcome));
                        outcome
                    };
                    server
                        .routers
                        .tracker
                        .spawn(finished.in_current_span())
                        .map_err(fail)
                        .and_then(ready)
                        .boxed()
                }
                None => call.boxed(),
            };
            ToolCall {
                call,
                tool,
                arguments,
                questions,
                pending: BTreeMap::new(),
                progress,
                destructive,
                released,
            }
        }
    };
    let pause = |paused: ToolCall| {
        let state = Uuid::new_v4().to_string();
        let inputs = paused
            .pending
            .iter()
            .map(|(key, Question { request: input, .. })| (key.clone(), input.clone()))
            .collect();
        let required = InputRequiredResult::new(Some(inputs), Some(state.clone()));
        let (calls, expiring) = (Arc::clone(&server.paused), state.clone());
        let expiry = AbortOnDropHandle::new(
            server.routers.tracker.spawn(
                time::sleep(server.retention)
                    .map(move |()| drop(calls.with_mut(|held| held.remove(&expiring)))),
            ),
        );
        drop(
            server
                .paused
                .with_mut(|waiting| waiting.insert(state, (paused, expiry))),
        );
        CallToolResponse::from(required)
    };
    if running.pending.is_empty() {
        let mut asked = Vec::new();
        let task_after = server.task_after.filter(|_| {
            context
                .client_capabilities()
                .is_some_and(|capabilities| capabilities.supports_tasks())
        });
        tokio::select! {
            biased;
            Some(()) = OptionFuture::from(task_after.map(time::sleep)) => {
                let options = TaskOptions::default().with_ttl_ms(server.retention.as_millis().saturating_cast::<u64>());
                let spawned = server.tasks.spawn(options, |task: TaskContext| {
                    server.routers.tracker.track_future(async move {
                        let ToolCall { mut call, questions, pending, progress, destructive: outlives, released, .. } = running;
                        let questioned = stream::iter(pending).chain(UnboundedReceiverStream::new(questions)).map(Either::Left);
                        let reported = WatchStream::new(progress.0.subscribe()).filter_map(|latest| ready(latest.and_then(|update| update.message))).map(Either::Right);
                        let side = stream::select(questioned, reported).for_each_concurrent(None, |item| {
                            let task = task.clone();
                            async move {
                                match item {
                                    Either::Left((key, Question { request: input, responder })) => deliver(&key, responder, task.request_input(key.clone(), input).await),
                                    Either::Right(message) => task.set_status_message(message),
                                }
                            }
                        });
                        let settled = async {
                            let completed = tokio::select! {
                                biased;
                                completed = &mut call => completed,
                                () = task.cancelled() => {
                                    drop(released);
                                    outlives.ok_or(TaskExit::Cancelled)?;
                                    call.await
                                }
                            };
                            match completed? {
                                CallToolResponse::Complete(result) => Ok(result),
                                _ => Err(TaskExit::Error(fail(ServiceError::UnexpectedResponse))),
                            }
                        };
                        match future::select(pin!(settled), pin!(side)).await {
                            Either::Left((settled, _)) => settled,
                            Either::Right(((), settled)) => settled.await,
                        }
                    })
                    .boxed()
                });
                Ok(CreateTaskResult::new(spawned).into())
            }
            1.. = running.questions.recv_many(&mut asked, usize::MAX) => {
                running.pending.extend(asked);
                Ok(pause(running))
            }
            completed = running.progress.relay(&context, &mut running.call) => completed,
            () = context.ct.cancelled() => Err(fail(ServiceError::Cancelled { reason: None })),
        }
    } else {
        Ok(pause(running))
    }
}

fn rank_nearest<T>(given: &str, names: impl IntoIterator<Item = T>) -> Vec<T>
where
    T: AsRef<str>,
{
    let similarity = |name: &T| strsim::normalized_damerau_levenshtein(given, name.as_ref());
    names
        .into_iter()
        .k_largest_by(3, |left, right| {
            similarity(left).total_cmp(&similarity(right))
        })
        .collect()
}

fn deliver(key: &str, responder: oneshot::Sender<Value>, answer: Result<Value, TaskExit>) {
    match answer {
        Ok(answer) => responder.send(answer).unwrap_or_else(|unawaited| tracing::debug!(question = key, %unawaited, "question no longer awaits its answer")),
        Err(exit) => tracing::debug!(question = key, ?exit, "task input ended unanswered"),
    }
}
