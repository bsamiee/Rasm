#![expect(deprecated, reason = "opentelemetry-semantic-conventions deprecates its MCP and GenAI names as moved to the GenAI conventions repository, which publishes no crate")]

use core::iter;
use std::borrow::Cow;
use std::sync::{LazyLock, OnceLock};

use opentelemetry::metrics::Histogram;
use opentelemetry::propagation::Extractor;
use opentelemetry::{KeyValue, StringValue, global};
use opentelemetry_semantic_conventions::attribute::{
    ERROR_TYPE, GEN_AI_OPERATION_NAME, GEN_AI_PROMPT_NAME, GEN_AI_TOOL_NAME, JSONRPC_REQUEST_ID, MCP_METHOD_NAME, MCP_PROTOCOL_VERSION, MCP_RESOURCE_URI, RPC_RESPONSE_STATUS_CODE,
};
use opentelemetry_semantic_conventions::metric::{MCP_SERVER_OPERATION_DURATION, MCP_SERVER_SESSION_DURATION};
use rasm_telemetry::spans::{Call, duration};
use rmcp::model::{ErrorCode, MetaObject, ProtocolVersion};
use rmcp::service::RequestContext;
use rmcp::{ErrorData, RoleServer};
use serde_json::Value;
use tokio::time::Instant;
use tokio_util::sync::CancellationToken;
use tracing::Span;
use tracing::field::Empty;

// --- [CONSTANTS] -----------------------------------------------------------------------

pub const TARGET: &str = env!("CARGO_CRATE_NAME");

const BOUNDARIES: [f64; 14] = [0.01, 0.02, 0.05, 0.1, 0.2, 0.5, 1.0, 2.0, 5.0, 10.0, 30.0, 60.0, 120.0, 300.0];

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug)]
pub(crate) enum Target {
    Tool(Cow<'static, str>),
    Prompt(String),
    Resource(String),
}

struct Carrier<'meta>(&'meta MetaObject);

impl Extractor for Carrier<'_> {
    fn get(&self, key: &str) -> Option<&str> { self.0.get(key).and_then(Value::as_str) }

    fn keys(&self) -> Vec<&str> { self.0.keys().map(String::as_str).collect() }
}

// --- [SERVICES] ------------------------------------------------------------------------

#[derive(Debug)]
pub(crate) struct Instrumentation {
    pub(crate) call: Call,
    cancelled: CancellationToken,
    pub(crate) version: Option<ProtocolVersion>,
    pub(crate) failed: bool,
}

impl Instrumentation {
    pub(crate) fn start(method: Cow<'static, str>, target: Option<Target>, context: &RequestContext<RoleServer>) -> Self {
        let (name, uri, operation, subject) = match target {
            Some(Target::Tool(tool)) => (format!("{method} {tool}"), None, Some(KeyValue::new(GEN_AI_OPERATION_NAME, "execute_tool")), Some(KeyValue::new(GEN_AI_TOOL_NAME, tool))),
            Some(Target::Prompt(prompt)) => (format!("{method} {prompt}"), None, None, Some(KeyValue::new(GEN_AI_PROMPT_NAME, prompt))),
            Some(Target::Resource(uri)) => (method.to_string(), Some(uri), None, None),
            None => (method.to_string(), None, None, None),
        };
        let span = tracing::info_span!(
            "request",
            otel.name = name,
            otel.kind = "server",
            { MCP_METHOD_NAME } = Empty,
            { MCP_PROTOCOL_VERSION } = Empty,
            { GEN_AI_OPERATION_NAME } = Empty,
            { GEN_AI_TOOL_NAME } = Empty,
            { GEN_AI_PROMPT_NAME } = Empty,
            { MCP_RESOURCE_URI } = uri.as_deref(),
            { JSONRPC_REQUEST_ID } = %context.id,
            { ERROR_TYPE } = Empty,
            { RPC_RESPONSE_STATUS_CODE } = Empty,
        );
        let attributes = iter::once(KeyValue::new(MCP_METHOD_NAME, method))
            .chain(operation)
            .chain(subject)
            .inspect(|attribute| {
                span.record(attribute.key.as_str(), attribute.value.as_str().as_ref());
            })
            .collect::<Vec<_>>();
        let parent = global::get_text_map_propagator(|propagator| propagator.extract(&Carrier(&context.meta)));
        let call = Call::start(span, Some(parent), attributes);
        call.span.follows_from(context.meta.get_traceparent().and_then(|_| Span::current().id()));
        Self { call, cancelled: context.ct.clone(), version: context.protocol_version(), failed: false }
    }

    pub(crate) fn finish<T>(self, result: Result<T, ErrorData>) -> Result<T, ErrorData> {
        static OPERATION: LazyLock<Histogram<f64>> = LazyLock::new(|| duration(env!("CARGO_PKG_NAME"), MCP_SERVER_OPERATION_DURATION, BOUNDARIES.to_vec()));
        let Self { mut call, cancelled, version, failed } = self;
        call.attributes.extend(version.map(|version| {
            call.span.record(MCP_PROTOCOL_VERSION, version.as_str());
            KeyValue::new(MCP_PROTOCOL_VERSION, version.as_str().to_owned())
        }));
        let named = |kind: &'static str| Some((StringValue::from(kind), Cow::Borrowed(kind)));
        let refused = result.as_ref().err();
        let status = refused.map(|error| StringValue::from(error.code.0.to_string()));
        let failure = match refused {
            _ if cancelled.is_cancelled() => named("cancelled"),
            None if failed => named("tool_error"),
            None | Some(ErrorData { code: ErrorCode::PARSE_ERROR | ErrorCode::INVALID_REQUEST | ErrorCode::METHOD_NOT_FOUND | ErrorCode::INVALID_PARAMS | ErrorCode::RESOURCE_NOT_FOUND, .. }) => None,
            Some(error) => status.clone().map(|status| (status, error.message.clone())),
        };
        call.finish(&OPERATION, status, failure);
        result
    }
}

#[derive(Debug, Default)]
pub(crate) struct Session(OnceLock<(Instant, ProtocolVersion)>);

impl Session {
    pub(crate) fn open(&self, version: &ProtocolVersion) { self.0.get_or_init(|| (Instant::now(), version.clone())); }
}

impl Drop for Session {
    fn drop(&mut self) {
        static SESSION: LazyLock<Histogram<f64>> = LazyLock::new(|| duration(env!("CARGO_PKG_NAME"), MCP_SERVER_SESSION_DURATION, BOUNDARIES.to_vec()));
        self.0.take().into_iter().for_each(|(opened, version)| SESSION.record(opened.elapsed().as_secs_f64(), &[KeyValue::new(MCP_PROTOCOL_VERSION, version.as_str().to_owned())]));
    }
}
