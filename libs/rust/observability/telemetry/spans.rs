use std::borrow::Cow;

use opentelemetry::metrics::Histogram;
use opentelemetry::trace::Status;
use opentelemetry::{Context, InstrumentationScope, KeyValue, StringValue, global};
use opentelemetry_semantic_conventions::SCHEMA_URL;
use opentelemetry_semantic_conventions::attribute::{ERROR_TYPE, RPC_RESPONSE_STATUS_CODE};
use tokio::time::Instant;
use tracing::Span;
use tracing_opentelemetry::{OpenTelemetrySpanExt as _, SetParentError};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug)]
pub struct Call {
    pub span: Span,
    pub started: Instant,
    pub attributes: Vec<KeyValue>,
}

impl Call {
    pub fn start(span: Span, parent: Option<Context>, attributes: impl IntoIterator<Item = KeyValue>) -> Self {
        parent.into_iter().for_each(|context| {
            let (Ok(()) | Err(SetParentError::LayerNotFound | SetParentError::SpanDisabled | SetParentError::AlreadyStarted)) = span.set_parent(context);
        });
        Self { span, started: Instant::now(), attributes: attributes.into_iter().collect() }
    }

    pub fn finish(self, duration: &Histogram<f64>, status: Option<StringValue>, failure: Option<(StringValue, Cow<'static, str>)>) {
        let (Self { span, started, mut attributes }, (kind, description)) = (self, failure.unzip());
        attributes.extend([(RPC_RESPONSE_STATUS_CODE, status), (ERROR_TYPE, kind)].into_iter().filter_map(|(key, value)| {
            let value = value?;
            span.record(key, value.as_str());
            Some(KeyValue::new(key, value))
        }));
        description.into_iter().for_each(|description| span.set_status(Status::error(description)));
        duration.record(started.elapsed().as_secs_f64(), &attributes);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

#[must_use]
pub fn duration(package: &'static str, name: &'static str, boundaries: Vec<f64>) -> Histogram<f64> {
    let meter = global::meter_with_scope(scope(package));
    let histogram = meter.f64_histogram(name).with_unit("s");
    match &boundaries {
        [] => histogram,
        _ => histogram.with_boundaries(boundaries),
    }
    .build()
}

pub(super) fn scope(package: &'static str) -> InstrumentationScope { InstrumentationScope::builder(package).with_schema_url(SCHEMA_URL).build() }
