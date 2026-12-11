use core::time::Duration;
use std::collections::BTreeSet;
use std::sync::Arc;
use std::sync::nonpoison::{Condvar, Mutex};

use enum_map::EnumMap;
use opentelemetry::logs::{AnyValue, Severity};
use opentelemetry::{InstrumentationScope, Key, KeyValue};
use opentelemetry_sdk::Resource;
use opentelemetry_sdk::error::{OTelSdkError, OTelSdkResult};
use opentelemetry_sdk::logs::{InMemoryLogExporter, LogProcessor, SdkLogRecord, SdkLoggerProvider};
use opentelemetry_sdk::metrics::data::ResourceMetrics;
use opentelemetry_sdk::metrics::reader::MetricReader;
use opentelemetry_sdk::metrics::{InMemoryMetricExporter, InstrumentKind, Pipeline, SdkMeterProvider, Temporality};
use opentelemetry_sdk::trace::{InMemorySpanExporter, SdkTracerProvider, Span, SpanData, SpanProcessor};
use rasm_telemetry::ObservabilityError;
use rasm_telemetry::export::{self, Providers};
use tracing::subscriber;
use tracing_subscriber::layer::SubscriberExt as _;

use crate::logs::Capture;
use crate::{Failure, Missing};

// --- [SERVICES] ------------------------------------------------------------------------

#[derive(Clone, Debug, Default)]
struct Blocked(Arc<(Mutex<bool>, Condvar)>);

impl Blocked {
    fn wait_for_release(&self) {
        let (released, ready) = &*self.0;
        ready.wait_while(&mut released.lock(), |held| !*held);
    }

    fn release(&self) {
        let (released, ready) = &*self.0;
        *released.lock() = true;
        ready.notify_all();
    }
}

impl SpanProcessor for Blocked {
    fn on_start(&self, _: &mut Span, _: &opentelemetry::Context) {}

    fn on_end(&self, _: SpanData) {}

    fn force_flush(&self) -> OTelSdkResult { Ok(()) }

    fn shutdown_with_timeout(&self, _: Duration) -> OTelSdkResult {
        self.wait_for_release();
        Ok(())
    }
}

impl LogProcessor for Blocked {
    fn emit(&self, _: &mut SdkLogRecord, _: &InstrumentationScope) {}

    fn force_flush(&self) -> OTelSdkResult { Ok(()) }

    fn shutdown_with_timeout(&self, _: Duration) -> OTelSdkResult {
        self.wait_for_release();
        Ok(())
    }
}

impl MetricReader for Blocked {
    fn register_pipeline(&self, _: std::sync::Weak<Pipeline>) {}

    fn collect(&self, _: &mut ResourceMetrics) -> OTelSdkResult { Ok(()) }

    fn force_flush(&self) -> OTelSdkResult { Ok(()) }

    fn shutdown_with_timeout(&self, _: Duration) -> OTelSdkResult {
        self.wait_for_release();
        Ok(())
    }

    fn temporality(&self, _: InstrumentKind) -> Temporality { Temporality::Cumulative }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

#[test]
fn exporters_suppress_sdk_and_transport_noise_but_preserve_http_tracing_and_fatal_events() -> Result<(), Failure> {
    let spans = InMemorySpanExporter::default();
    let logs = InMemoryLogExporter::default();
    let resource = Resource::builder_empty().with_attribute(KeyValue::new("service.name", "fixture")).build();
    let providers = Providers::new(&resource, Some(spans.clone()), None::<InMemoryMetricExporter>, Some(logs.clone()));
    subscriber::with_default(tracing_subscriber::registry().with(providers.layer()), || {
        let span = tracing::info_span!(target: "fixture", "received");
        let _guard = span.enter();
        tracing::trace!(target: "tower_http", "http trace");
        tracing::debug!(target: "hyper", "transport debug");
        tracing::warn!(target: "hyper", "transport warning");
        tracing::error!(target: "opentelemetry::sdk", "recursive error");
        tracing::event!(name: "panic", target: "fixture", tracing::Level::ERROR, "panicked");
        tracing::error!(target: "fixture", "ordinary error");
    });
    providers.tracer.force_flush()?;
    providers.logger.as_ref().ok_or(Failure::Missing(Missing::LoggerProvider))?.force_flush()?;
    let records = logs.get_emitted_logs()?;
    let observed = records.iter().map(|log| (log.record.body(), log.record.severity_number())).collect::<Vec<_>>();
    assert_eq!(
        observed,
        vec![
            (Some(&AnyValue::from("http trace")), Some(Severity::Trace)),
            (Some(&AnyValue::from("transport warning")), Some(Severity::Warn)),
            (Some(&AnyValue::from("panicked")), Some(Severity::Fatal)),
            (Some(&AnyValue::from("ordinary error")), Some(Severity::Error)),
        ]
    );
    assert_eq!(spans.get_finished_spans()?.iter().map(|span| span.name.as_ref()).collect::<Vec<_>>(), vec!["received"]);
    assert_eq!(records.iter().map(|record| record.resource.get(&Key::new("service.name"))).collect::<Vec<_>>(), vec![Some("fixture".into()); 4]);
    providers.shutdown(Duration::from_secs(1)).map_err(|_| Failure::Missing(Missing::SuccessfulProviderShutdown))?;
    Ok(())
}

#[test]
fn diagnostics_deduplicate_sdk_per_callsite_not_per_message_or_non_sdk_events() -> Result<(), Failure> {
    use tracing_subscriber::Layer as _;
    let output = Capture::default();
    subscriber::with_default(tracing_subscriber::registry().with(crate::logs::format(&output).with_filter(export::diagnostics())), || {
        (0..3).for_each(|index| {
            tracing::warn!(target: "opentelemetry::sdk", index, "sdk warning");
            tracing::warn!(target: "fixture", index, "application warning");
        });
        tracing::warn!(target: "opentelemetry::sdk", "different callsite");
    });
    let records = output.records()?;
    assert_eq!(
        records.iter().filter_map(|record| record["body"].as_str()).collect::<Vec<_>>(),
        vec!["sdk warning", "application warning", "application warning", "application warning", "different callsite"]
    );
    Ok(())
}

#[test]
fn resource_does_not_leak_command_line_arguments_when_exporting() {
    let exported = EnumMap::from_array([true, false, false]);
    let resource = export::resource(exported, [KeyValue::new("fixture.id", 41_i64)]).build();
    assert_eq!(resource.get(&Key::new("process.command_args")), None);
    assert_eq!(resource.get(&Key::new("process.pid")), Some(i64::from(std::process::id()).into()));
    assert_eq!(resource.get(&Key::new("fixture.id")), Some(41_i64.into()));
}

#[test]
fn disabled_exporters_keep_program_resource_without_process_detection() {
    let resource = export::resource(EnumMap::from_array([false; 3]), [KeyValue::new("fixture.id", 42_i64)]).build();
    assert_eq!((resource.get(&Key::new("fixture.id")), resource.get(&Key::new("process.pid")), resource.get(&Key::new("process.command_args"))), (Some(42_i64.into()), None, None));
}

#[tokio::test(start_paused = true)]
async fn blocking_shutdown_uses_one_real_deadline_even_when_tokio_time_is_frozen() -> Result<(), Failure> {
    let blocked = Blocked::default();
    let providers = Providers {
        tracer: SdkTracerProvider::builder().with_span_processor(blocked.clone()).build(),
        meter: Some(SdkMeterProvider::builder().with_reader(blocked.clone()).build()),
        logger: Some(SdkLoggerProvider::builder().with_log_processor(blocked.clone()).build()),
        exported: EnumMap::from_array([true; 3]),
    };
    let limit = Duration::from_millis(100);
    let started = jiff::Timestamp::now();
    let outcome = providers.shutdown(limit);
    let elapsed = jiff::Timestamp::now().duration_since(started);
    blocked.release();
    let Err(errors) = outcome else {
        return Err(Failure::Missing(Missing::TimedOutProviders));
    };
    let signals = errors
        .iter()
        .map(|error| match error {
            ObservabilityError::Provider { signal, source: OTelSdkError::Timeout(duration) } if *duration == limit => Ok(signal.to_string()),
            ObservabilityError::Exporter { .. }
            | ObservabilityError::Thread { .. }
            | ObservabilityError::Provider { .. }
            | ObservabilityError::Scope { .. }
            | ObservabilityError::Reload(_)
            | ObservabilityError::Dispatch
            | ObservabilityError::Forward
            | ObservabilityError::Folder => Err(Failure::Missing(Missing::PerSignalProviderTimeout)),
        })
        .collect::<Result<BTreeSet<_>, _>>()?;
    assert_eq!(signals, BTreeSet::from(["traces".to_owned(), "metrics".to_owned(), "logs".to_owned()]));
    assert!(elapsed < jiff::SignedDuration::from_millis(220), "one 100 ms deadline exceeded: {elapsed}");
    Ok(())
}
