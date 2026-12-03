#![expect(deprecated, reason = "opentelemetry-semantic-conventions deprecates its MCP and GenAI names as moved to the GenAI conventions repository, which publishes no crate")]

use core::iter;
use std::borrow::Cow;
use std::sync::{LazyLock, OnceLock};

use opentelemetry::metrics::Histogram;
use opentelemetry::propagation::Extractor;
use opentelemetry::{KeyValue, StringValue};
use opentelemetry_semantic_conventions::attribute::{
    ERROR_TYPE, GEN_AI_OPERATION_NAME, GEN_AI_PROMPT_NAME, GEN_AI_TOOL_NAME, JSONRPC_REQUEST_ID, MCP_METHOD_NAME, MCP_PROTOCOL_VERSION, MCP_RESOURCE_URI, RPC_RESPONSE_STATUS_CODE,
};
use opentelemetry_semantic_conventions::metric::{MCP_SERVER_OPERATION_DURATION, MCP_SERVER_SESSION_DURATION};
use rasm_telemetry::Call;
use rmcp::model::{ErrorCode, InitializeResult, MetaObject, ProtocolVersion};
use rmcp::service::RequestContext;
use rmcp::{ErrorData, RoleServer};
use serde_json::Value;
use tokio::time::Instant;
use tokio_util::sync::CancellationToken;
use tracing::field::Empty;
use tracing::{Instrument as _, Span};

use crate::shared::Answer;

// --- [CONSTANTS] -----------------------------------------------------------------------

const BOUNDARIES: [f64; 14] = [0.01, 0.02, 0.05, 0.1, 0.2, 0.5, 1.0, 2.0, 5.0, 10.0, 30.0, 60.0, 120.0, 300.0];

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug)]
pub(crate) enum Target {
    Tool(String),
    Prompt(String),
    Resource(String),
}

#[derive(Debug, derive_more::Display)]
#[display(rename_all = "snake_case")]
enum Failure {
    Cancelled,
    ToolError,
}

struct Carrier<'meta>(&'meta MetaObject);

impl Extractor for Carrier<'_> {
    fn get(&self, key: &str) -> Option<&str> { self.0.get(key).and_then(Value::as_str) }

    fn keys(&self) -> Vec<&str> { self.0.keys().map(String::as_str).collect() }
}

// --- [SERVICES] ------------------------------------------------------------------------

#[derive(Debug)]
pub(crate) struct Instrumentation {
    call: Call,
    cancelled: CancellationToken,
}

impl Instrumentation {
    pub(crate) fn start(method: &str, target: Option<Target>, context: &RequestContext<RoleServer>) -> Self {
        let (name, uri, attributes) = match target {
            Some(Target::Tool(tool)) => (format!("{method} {tool}"), None, vec![KeyValue::new(GEN_AI_OPERATION_NAME, "execute_tool"), KeyValue::new(GEN_AI_TOOL_NAME, tool)]),
            Some(Target::Prompt(prompt)) => (format!("{method} {prompt}"), None, vec![KeyValue::new(GEN_AI_PROMPT_NAME, prompt)]),
            Some(Target::Resource(uri)) => (method.to_owned(), Some(uri), Vec::new()),
            None => (method.to_owned(), None, Vec::new()),
        };
        let stated = context.protocol_version().map(|version| KeyValue::new(MCP_PROTOCOL_VERSION, version.as_str().to_owned()));
        let attributes = Vec::from_iter(iter::chain([KeyValue::new(MCP_METHOD_NAME, method.to_owned())], attributes).chain(stated));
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
        for attribute in &attributes {
            span.record(attribute.key.as_str(), attribute.value.as_str().as_ref());
        }
        let call = Call::start(span, Some(&Carrier(&context.meta)), attributes);
        if context.meta.get_traceparent().is_some() {
            call.span.follows_from(Span::current());
        }
        Self { call, cancelled: context.ct.clone() }
    }

    pub(crate) async fn run<T>(self, call: impl Future<Output = Result<T, ErrorData>>) -> Result<T, ErrorData>
    where T: Answer {
        static OPERATION: LazyLock<Histogram<f64>> = LazyLock::new(|| rasm_telemetry::duration(env!("CARGO_PKG_NAME"), MCP_SERVER_OPERATION_DURATION, BOUNDARIES.to_vec()));
        let Self { call: mut measured, cancelled } = self;
        let result = call.instrument(measured.span.clone()).await;
        if let Some(version) = result.as_ref().ok().and_then(T::negotiated) {
            measured.span.record(MCP_PROTOCOL_VERSION, version.as_str());
            measured.attributes.push(KeyValue::new(MCP_PROTOCOL_VERSION, version.as_str().to_owned()));
        }
        let status = result.as_ref().err().map(|error| StringValue::from(error.code.0.to_string()));
        let failure = match (&result, cancelled.is_cancelled()) {
            (Ok(_) | Err(_), true) => Some((Failure::Cancelled.to_string(), None)),
            (Ok(value), false) if value.failed() => Some((Failure::ToolError.to_string(), None)),
            (
                Ok(_) | Err(ErrorData { code: ErrorCode::PARSE_ERROR | ErrorCode::INVALID_REQUEST | ErrorCode::METHOD_NOT_FOUND | ErrorCode::INVALID_PARAMS | ErrorCode::RESOURCE_NOT_FOUND, .. }),
                false,
            ) => None,
            (Err(ErrorData { code, message, .. }), false) => Some((code.0.to_string(), Some(message.clone()))),
        };
        measured.finish(&OPERATION, status, failure.map(|(kind, message)| (kind.clone().into(), message.unwrap_or(Cow::Owned(kind)))));
        result
    }
}

#[derive(Debug, Default)]
pub(crate) struct Session(OnceLock<(Instant, ProtocolVersion)>);

impl Session {
    pub(crate) fn open(&self, result: &InitializeResult) { self.0.get_or_init(|| (Instant::now(), result.protocol_version.clone())); }
}

impl Drop for Session {
    fn drop(&mut self) {
        static SESSION: LazyLock<Histogram<f64>> = LazyLock::new(|| rasm_telemetry::duration(env!("CARGO_PKG_NAME"), MCP_SERVER_SESSION_DURATION, BOUNDARIES.to_vec()));
        if let Some((opened, version)) = self.0.take() {
            SESSION.record(opened.elapsed().as_secs_f64(), &[KeyValue::new(MCP_PROTOCOL_VERSION, version.as_str().to_owned())]);
        }
    }
}
