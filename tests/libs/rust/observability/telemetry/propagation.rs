use core::panic::Location;
use std::ffi::OsStr;
use std::process::Command;
use std::sync::LazyLock;

use opentelemetry::propagation::Injector as _;
use proptest::test_runner::TestCaseError;
use proptest::{prop_assert, prop_assert_eq, property_test};
use rasm_telemetry::propagation::Environment;
use rstest::rstest;

use crate::errors::Failure;

// --- [TESTS] ---------------------------------------------------------------------------

#[rstest]
#[case::trace_context("traceparent", "TRACEPARENT")]
#[case::baggage("Baggage", "BAGGAGE")]
#[case::separator("trace-state", "TRACE_STATE")]
#[case::initial_digit("3rd.header", "_3RD_HEADER")]
#[case::empty("", "_")]
#[case::non_ascii("élan", "_LAN")]
fn carrier_normalizes_header_names_and_preserves_values(#[case] key: &str, #[case] expected: &str) {
    let mut command = Command::new("fixture");
    Environment(&mut command).set(key, " Mixed=Case;  ".to_owned());
    assert_eq!(command.get_envs().collect::<Vec<_>>(), [(OsStr::new(expected), Some(OsStr::new(" Mixed=Case;  ")))]);
}

#[property_test]
fn every_injected_key_is_a_portable_variable_and_value_is_unchanged(key: String, #[strategy = "[^\\x00]*"] value: String) -> proptest::test_runner::TestCaseResult {
    static PORTABLE: LazyLock<Result<regex::Regex, regex::Error>> = LazyLock::new(|| regex::Regex::new("^[A-Z_][A-Z0-9_]*$"));
    let mut command = Command::new("fixture");
    Environment(&mut command).set(&key, value.clone());
    let (name, held) = command.get_envs().next().ok_or_else(|| TestCaseError::fail("missing environment entry"))?;
    prop_assert!(PORTABLE.as_ref()?.is_match(name.to_str().ok_or_else(|| TestCaseError::fail("non-Unicode inserted name"))?), "non-portable variable {name:?} for {key:?}");
    prop_assert_eq!(held, Some(OsStr::new(&value)));
    Ok(())
}

#[tokio::test(start_paused = true)]
async fn call_propagates_w3c_parent_and_records_elapsed_seconds_and_failure_labels() -> Result<(), Failure> {
    use core::time::Duration;
    use std::collections::{BTreeMap, HashMap};

    use opentelemetry::propagation::TextMapPropagator as _;
    use opentelemetry::trace::{SpanId, Status, TraceId, TracerProvider as _};
    use opentelemetry::{InstrumentationScope, KeyValue, global};
    use opentelemetry_sdk::metrics::data::{AggregatedMetrics, MetricData};
    use opentelemetry_sdk::metrics::{InMemoryMetricExporter, SdkMeterProvider};
    use opentelemetry_sdk::propagation::TraceContextPropagator;
    use opentelemetry_sdk::trace::{InMemorySpanExporter, SdkTracerProvider};
    use rasm_telemetry::spans::{Call, duration};
    use tracing::Instrument as _;
    use tracing_subscriber::layer::SubscriberExt as _;

    let spans = InMemorySpanExporter::default();
    let metrics = InMemoryMetricExporter::default();
    let tracer = SdkTracerProvider::builder().with_simple_exporter(spans.clone()).build();
    let meter = SdkMeterProvider::builder().with_periodic_exporter(metrics.clone()).build();
    global::set_meter_provider(meter.clone());

    let carrier = HashMap::from([("traceparent".to_owned(), "00-0123456789abcdef0123456789abcdef-fedcba9876543210-01".to_owned())]);
    let parent = TraceContextPropagator::new().extract(&carrier);
    let duration = duration("fixture", "rpc.duration", vec![0.25, 0.75, 1.25]);
    let scope = InstrumentationScope::builder("fixture").with_version(env!("CARGO_PKG_VERSION")).build();
    let call = tracing::subscriber::with_default(tracing_subscriber::registry().with(tracing_opentelemetry::layer().with_tracer(tracer.tracer_with_scope(scope))), || {
        let span = tracing::info_span!("read", { "rpc.response.status_code" } = tracing::field::Empty, { "error.type" } = tracing::field::Empty);
        Call::start(span, Some(parent), [KeyValue::new("rpc.method", "read")])
    });
    let elapsed = Duration::from_millis(500);
    tokio::time::advance(elapsed).await;
    let active = call.span.clone();
    async { call.finish(&duration, Some("503".into()), Some(("unavailable".into(), "storage offline".into()))) }.instrument(active).await;
    tracer.force_flush()?;
    meter.force_flush()?;

    let finished = spans.get_finished_spans()?;
    let [span] = finished.as_array().ok_or(Location::caller())?;
    assert_eq!(span.span_context.trace_id(), TraceId::from_hex("0123456789abcdef0123456789abcdef")?);
    assert_eq!(span.parent_span_id, SpanId::from_hex("fedcba9876543210")?);
    assert_eq!(span.status, Status::error("storage offline"));
    let labels =
        span.attributes.iter().filter(|attr| ["rpc.response.status_code", "error.type"].contains(&attr.key.as_str())).map(|attr| (attr.key.as_str(), attr.value.as_str())).collect::<BTreeMap<_, _>>();
    assert_eq!(labels, BTreeMap::from([("rpc.response.status_code", "503".into()), ("error.type", "unavailable".into())]));

    let finished_metrics = metrics.get_finished_metrics()?;
    let metric = crate::metrics::measurements(&finished_metrics).find(|metric| metric.name() == "rpc.duration").ok_or(Location::caller())?;
    assert_eq!(metric.unit(), "s");
    let histogram = match metric.data() {
        AggregatedMetrics::F64(MetricData::Histogram(histogram)) => Ok(histogram),
        _ => Err(Location::caller()),
    }?;
    let mut points = histogram.data_points();
    let point = points.next().ok_or(Location::caller())?;
    core::assert_matches!(points.next(), None, "expected one histogram point");
    assert_eq!(point.count(), 1);
    assert_eq!(
        point.attributes().map(|attr| (attr.key.as_str(), attr.value.as_str())).collect::<BTreeMap<_, _>>(),
        BTreeMap::from([("rpc.method", "read".into()), ("rpc.response.status_code", "503".into()), ("error.type", "unavailable".into())])
    );
    assert_eq!(point.bucket_counts().collect::<Vec<_>>(), [0, 1, 0, 0]);
    assert!((point.sum() - elapsed.as_secs_f64()).abs() < f64::EPSILON, "{elapsed:?} measured as {}", point.sum());

    tracer.shutdown()?;
    meter.shutdown()?;
    Ok(())
}
