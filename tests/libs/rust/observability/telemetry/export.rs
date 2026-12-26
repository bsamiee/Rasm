use core::panic::Location;
use core::time::Duration;
use std::collections::HashSet;
use std::sync::{Arc, OnceLock};
use std::time::SystemTime;

use enum_map::enum_map;
use opentelemetry::logs::{AnyValue, Severity};
use opentelemetry::metrics::MeterProvider as _;
use opentelemetry::trace::{SpanKind, Status};
use opentelemetry::{InstrumentationScope, Key, KeyValue};
use opentelemetry_sdk::Resource;
use opentelemetry_sdk::error::{OTelSdkError, OTelSdkResult};
use opentelemetry_sdk::logs::{InMemoryLogExporter, LogProcessor, SdkLogRecord, SdkLoggerProvider};
use opentelemetry_sdk::metrics::data::{AggregatedMetrics, MetricData, ResourceMetrics, ScopeMetrics};
use opentelemetry_sdk::metrics::reader::MetricReader;
use opentelemetry_sdk::metrics::{InMemoryMetricExporter, InMemoryMetricExporterBuilder, InstrumentKind, Pipeline, SdkMeterProvider, Temporality};
use opentelemetry_sdk::trace::{BatchSpanProcessor, InMemorySpanExporter, SdkTracerProvider, Span, SpanData, SpanProcessor};
use rasm_telemetry::ObservabilityError;
use rasm_telemetry::events::PANIC;
use rasm_telemetry::export::{self, Providers, Signal};
use rstest::rstest;
use tokio::runtime::Builder;
use tokio::time::Instant;
use tracing::subscriber;
use tracing_subscriber::layer::SubscriberExt as _;

use crate::errors::Failure;
use crate::logs::{Capture, bodies};

// --- [FIXTURES] ------------------------------------------------------------------------

#[derive(Clone, Debug, Default)]
struct Blocked(Arc<OnceLock<()>>);

impl LogProcessor for Blocked {
    fn emit(&self, _: &mut SdkLogRecord, _: &InstrumentationScope) {}

    fn force_flush(&self) -> OTelSdkResult { Ok(()) }

    fn shutdown_with_timeout(&self, _: Duration) -> OTelSdkResult {
        self.0.wait();
        Ok(())
    }
}

impl MetricReader for Blocked {
    fn register_pipeline(&self, _: std::sync::Weak<Pipeline>) {}

    fn collect(&self, _: &mut ResourceMetrics) -> OTelSdkResult { Ok(()) }

    fn force_flush(&self) -> OTelSdkResult { Ok(()) }

    fn shutdown_with_timeout(&self, _: Duration) -> OTelSdkResult {
        self.0.wait();
        Ok(())
    }

    fn temporality(&self, _: InstrumentKind) -> Temporality { Temporality::Cumulative }
}

impl SpanProcessor for Blocked {
    fn on_start(&self, _: &mut Span, _: &opentelemetry::Context) {}

    fn on_end(&self, _: SpanData) {}

    fn force_flush(&self) -> OTelSdkResult { Ok(()) }

    fn shutdown_with_timeout(&self, _: Duration) -> OTelSdkResult {
        self.0.wait();
        Ok(())
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

#[rstest]
#[case::enabled(true, 41)]
#[case::disabled(false, 42)]
fn resource_keeps_program_attributes_and_detects_process_without_arguments(#[case] exporting: bool, #[case] id: i64) {
    let exported = enum_map! { Signal::Traces => exporting, _ => false };
    let resource = export::resource(exported, [KeyValue::new("fixture.id", id)]).build();
    let process = exporting.then(|| i64::from(std::process::id()).into());
    assert_eq!(["fixture.id", "process.pid", "process.command_args"].map(|key| resource.get(&Key::new(key))), [Some(id.into()), process, None]);
}

#[test]
fn exporters_suppress_sdk_and_transport_noise_but_preserve_http_tracing_and_fatal_events() -> Result<(), Failure> {
    let spans = InMemorySpanExporter::default();
    let logs = InMemoryLogExporter::default();
    let resource = Resource::builder_empty().with_attribute(KeyValue::new("service.name", "fixture")).build();
    let processor = BatchSpanProcessor::builder(spans.clone()).build();
    let providers = Providers::new(&resource, Some(processor), None::<InMemoryMetricExporter>, Some(logs.clone()));

    subscriber::with_default(tracing_subscriber::registry().with(providers.layer()), || {
        let span = tracing::info_span!(target: "fixture", "received");
        let _guard = span.enter();
        tracing::trace!(target: "tower_http", "http trace");
        tracing::debug!(target: "hyper", "transport debug");
        tracing::warn!(target: "hyper", "transport warning");
        tracing::error!(target: "opentelemetry::sdk", "recursive error");
        tracing::event!(name: PANIC, target: "fixture", tracing::Level::ERROR, "panicked");
        tracing::error!(target: "fixture", "ordinary error");
    });

    let scope = InstrumentationScope::builder("fixture").with_version("1").build();
    let started = SystemTime::UNIX_EPOCH + Duration::from_secs(1);
    let elapsed = Duration::from_millis(240);
    providers.record_span(scope.clone(), "handoff", started, elapsed, Some("disconnected"), || [KeyValue::new("attempts", 2_i64)]);
    providers.tracer.force_flush()?;
    providers.logger.as_ref().ok_or(Location::caller())?.force_flush()?;
    let records = logs.get_emitted_logs()?;
    let observed = records.iter().map(|log| (log.record.body(), log.record.severity_number())).collect::<Vec<_>>();
    assert_eq!(observed, vec![
        (Some(&AnyValue::from("http trace")), Some(Severity::Trace)),
        (Some(&AnyValue::from("transport warning")), Some(Severity::Warn)),
        (Some(&AnyValue::from("panicked")), Some(Severity::Fatal)),
        (Some(&AnyValue::from("ordinary error")), Some(Severity::Error)),
    ]);
    let finished = spans.get_finished_spans()?;
    assert_eq!(finished.iter().map(|span| span.name.as_ref()).collect::<Vec<_>>(), ["received", "handoff"]);
    let handoff = finished.last().ok_or(Location::caller())?;
    assert_eq!(
        (&handoff.instrumentation_scope, &handoff.span_kind, handoff.start_time, handoff.end_time, &handoff.status, handoff.attributes.as_slice()),
        (&scope, &SpanKind::Internal, started, started + elapsed, &Status::error("disconnected"), &[KeyValue::new("attempts", 2_i64)][..]),
    );
    assert_eq!(records.iter().map(|record| record.resource.get(&Key::new("service.name"))).collect::<Vec<_>>(), vec![Some("fixture".into()); 4]);
    core::assert_matches!(providers.shutdown(Duration::from_secs(1)), Ok(()));
    Ok(())
}

#[test]
fn exporter_keeps_delta_exponential_histograms_without_minimum_or_maximum() -> Result<(), Failure> {
    let metrics = InMemoryMetricExporterBuilder::new().with_temporality(Temporality::Delta).build();
    let resource = Resource::builder_empty().build();
    let providers = Providers::new(&resource, None::<Blocked>, Some(metrics.clone()), None::<InMemoryLogExporter>);
    let meter = providers.meter.as_ref().ok_or(Location::caller())?;
    let instrument = meter.meter_with_scope(InstrumentationScope::builder("fixture").build()).f64_histogram("run.duration").with_unit("s").build();
    [1.0, 2.0].into_iter().for_each(|seconds| instrument.record(seconds, &[]));
    meter.force_flush()?;
    let finished = metrics.get_finished_metrics()?;
    let data = finished.iter().flat_map(ResourceMetrics::scope_metrics).flat_map(ScopeMetrics::metrics).filter_map(|metric| match metric.data() {
        AggregatedMetrics::F64(MetricData::ExponentialHistogram(histogram)) =>
            Some(histogram.data_points().map(move |point| (histogram.temporality(), point.scale(), point.count(), point.sum(), point.min(), point.max()))),
        _ => None,
    });
    assert_eq!(data.flatten().collect::<Vec<_>>(), [(Temporality::Delta, 2, 2, 3.0, None, None)]);
    core::assert_matches!(providers.shutdown(Duration::from_secs(1)), Ok(()));
    Ok(())
}

#[test]
fn diagnostics_deduplicate_sdk_per_callsite_not_per_message_or_non_sdk_events() -> Result<(), Failure> {
    use tracing_subscriber::Layer as _;
    let output = Arc::new(Capture::default());
    subscriber::with_default(tracing_subscriber::registry().with(output.layer().with_filter(export::diagnostics())), || {
        (0..3).for_each(|index| {
            tracing::warn!(target: "opentelemetry::sdk", index, "sdk warning");
            tracing::warn!(target: "fixture", index, "application warning");
        });
        tracing::warn!(target: "opentelemetry::sdk", "different callsite");
    });
    let records = output.records()?;
    assert_eq!(bodies(&records).collect::<Vec<_>>(), ["sdk warning", "application warning", "application warning", "application warning", "different callsite"]);
    Ok(())
}

#[test]
fn blocking_shutdown_uses_one_real_deadline_even_when_tokio_time_is_frozen() -> Result<(), Failure> {
    let runtime = Builder::new_current_thread().enable_time().start_paused(true).build()?;
    let blocked = Blocked::default();
    let providers = Providers {
        tracer: SdkTracerProvider::builder().with_span_processor(blocked.clone()).build(),
        meter: Some(SdkMeterProvider::builder().with_reader(blocked.clone()).build()),
        logger: Some(SdkLoggerProvider::builder().with_log_processor(blocked.clone()).build()),
        exported: enum_map! { _ => true },
    };

    let (limit, started) = (Duration::from_millis(100), Instant::now());
    let outcome = {
        let _clock = runtime.enter();
        providers.shutdown(limit)
    };
    let elapsed = started.elapsed();
    assert_eq!(blocked.0.set(()), Ok(()));

    let failures = outcome.err().ok_or(Location::caller())?;
    let expected = HashSet::from([Signal::Traces, Signal::Metrics, Signal::Logs]);
    assert_eq!(failures.len().get(), expected.len());
    let signals = failures
        .iter()
        .filter_map(|error| match error {
            ObservabilityError::Provider { signal, source: OTelSdkError::Timeout(duration) } if *duration == limit => Some(*signal),
            _ => None,
        })
        .collect::<HashSet<_>>();
    assert_eq!(signals, expected);
    assert!((limit..Duration::from_millis(220)).contains(&elapsed), "shutdown finished outside one deadline: {elapsed:?}");
    Ok(())
}
