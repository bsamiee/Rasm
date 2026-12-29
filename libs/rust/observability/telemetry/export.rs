use core::time::Duration;
use std::collections::HashSet;
use std::error::Report;
use std::sync::mpsc::SendError;
use std::sync::nonpoison::Mutex;
use std::sync::oneshot::{self, RecvTimeoutError};
use std::time::{Instant, SystemTime};
use std::{env, thread};

use enum_map::{EnumMap, enum_map};
use nonempty_collections::NEVec;
use opentelemetry::logs::{LogRecord as _, Severity};
use opentelemetry::trace::{Span as _, Status, Tracer as _, TracerProvider as _};
use opentelemetry::{InstrumentationScope, KeyValue};
use opentelemetry_appender_tracing::layer::OpenTelemetryTracingBridge;
use opentelemetry_otlp::{
    ExporterBuildError, LogExporter, MetricExporter, OTEL_EXPORTER_OTLP_ENDPOINT, OTEL_EXPORTER_OTLP_LOGS_ENDPOINT, OTEL_EXPORTER_OTLP_METRICS_ENDPOINT, OTEL_EXPORTER_OTLP_TRACES_ENDPOINT,
    SpanExporter, WithExportConfig as _,
};
use opentelemetry_resource_detectors::{ContainerResourceDetector, HostResourceDetector, OsResourceDetector, ProcessResourceDetector, ServiceInstanceIdResourceDetector};
use opentelemetry_sdk::error::{OTelSdkError, OTelSdkResult};
use opentelemetry_sdk::logs::{LogProcessor, SdkLogRecord, SdkLoggerProvider};
use opentelemetry_sdk::metrics::exporter::PushMetricExporter;
use opentelemetry_sdk::metrics::{Aggregation, Instrument, InstrumentKind, SdkMeterProvider, Stream, Temporality};
use opentelemetry_sdk::resource::{EnvResourceDetector, ResourceBuilder, ResourceDetector as _, TelemetryResourceDetector};
use opentelemetry_sdk::trace::{BatchSpanProcessor, Sampler, SdkTracerProvider, SpanProcessor};
use opentelemetry_sdk::{Resource, logs};
use opentelemetry_semantic_conventions::SCHEMA_URL;
use opentelemetry_semantic_conventions::attribute::PROCESS_COMMAND_ARGS;
use tracing::{Level, Subscriber};
use tracing_subscriber::Layer;
use tracing_subscriber::filter::{LevelFilter, Targets, dynamic_filter_fn, filter_fn};
use tracing_subscriber::layer::Filter;
use tracing_subscriber::registry::LookupSpan;
use validated::Validated;

use crate::events::PANIC;
use crate::{ObservabilityError, spans};

// --- [VALUES] --------------------------------------------------------------------------

const SDK: &str = "opentelemetry";
pub const HISTOGRAM: Aggregation = Aggregation::Base2ExponentialHistogram { max_size: 20, max_scale: 2, record_min_max: false };

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, derive_more::Display, enum_map::Enum)]
#[display(rename_all = "lowercase")]
pub enum Signal {
    Traces,
    Metrics,
    Logs,
}

impl Signal {
    pub(super) const DISABLED: &str = "OTEL_SDK_DISABLED";

    #[must_use]
    pub fn configured(supported: &[Self]) -> EnumMap<Self, bool> {
        let disabled = env::var_os(Self::DISABLED).is_some_and(|value| value.eq_ignore_ascii_case("true"));
        EnumMap::from_fn(|signal: Self| {
            !disabled && supported.contains(&signal) && signal.selected(env::var_os(signal.exporter_variable()).filter(|value| !value.is_empty()).map(|value| value.eq_ignore_ascii_case("otlp")))
        })
    }

    pub(super) const fn exporter_variable(self) -> &'static str {
        match self {
            Self::Traces => "OTEL_TRACES_EXPORTER",
            Self::Metrics => "OTEL_METRICS_EXPORTER",
            Self::Logs => "OTEL_LOGS_EXPORTER",
        }
    }

    pub(super) fn selected(self, exporter: Option<bool>) -> bool {
        let endpoint = match self {
            Self::Traces => OTEL_EXPORTER_OTLP_TRACES_ENDPOINT,
            Self::Metrics => OTEL_EXPORTER_OTLP_METRICS_ENDPOINT,
            Self::Logs => OTEL_EXPORTER_OTLP_LOGS_ENDPOINT,
        };
        exporter.unwrap_or_else(|| [endpoint, OTEL_EXPORTER_OTLP_ENDPOINT].into_iter().filter_map(env::var_os).any(|value| !value.is_empty()))
    }
}

#[derive(Clone, Debug)]
pub struct Providers {
    pub export_traces: bool,
    pub tracer: SdkTracerProvider,
    pub meter: Option<SdkMeterProvider>,
    pub logger: Option<SdkLoggerProvider>,
}

impl Providers {
    pub fn new<S, M, L>(resource: impl Fn(Signal) -> Resource, spans: Option<S>, metrics: Option<(M, Aggregation)>, records: Option<L>) -> Self
    where
        S: SpanProcessor + 'static,
        M: PushMetricExporter,
        L: logs::LogExporter + 'static,
    {
        let tracer = SdkTracerProvider::builder().with_resource(resource(Signal::Traces));
        Self {
            export_traces: spans.is_some(),
            tracer: match spans {
                Some(processor) => tracer.with_span_processor(processor),
                None => tracer.with_sampler(Sampler::parent_based(Sampler::AlwaysOff)),
            }
            .build(),
            meter: metrics.map(|(exporter, histogram)| {
                let view = move |instrument: &Instrument| {
                    (instrument.kind() == InstrumentKind::Histogram).then_some(())?;
                    Stream::builder()
                        .with_aggregation(histogram.clone())
                        .build()
                        .inspect_err(|source| tracing::warn!(target: SDK, error = %Report::new(source.as_ref()), "histogram view unavailable"))
                        .ok()
                };
                SdkMeterProvider::builder().with_resource(resource(Signal::Metrics)).with_periodic_exporter(exporter).with_view(view).build()
            }),
            logger: records.map(|exporter| SdkLoggerProvider::builder().with_resource(resource(Signal::Logs)).with_log_processor(Fatal).with_batch_exporter(exporter).build()),
        }
    }

    pub fn otlp(exported: EnumMap<Signal, bool>, resource: &Resource, histogram: Aggregation) -> Result<Self, NEVec<ObservabilityError>> {
        Validated::from(exporter(exported, Signal::Traces, || SpanExporter::builder().build()))
            .map3(
                exporter(exported, Signal::Metrics, || MetricExporter::builder().build()).into(),
                exporter(exported, Signal::Logs, || LogExporter::builder().build()).into(),
                |spans, metrics, records| Self::new(|_| resource.clone(), spans.map(|exporter| BatchSpanProcessor::builder(exporter).build()), metrics.map(|exporter| (exporter, histogram)), records),
            )
            .ok()
    }

    #[must_use]
    pub fn otlp_http(resources: EnumMap<Signal, Option<&Resource>>, timeout: Duration, temporality: Option<Temporality>, histogram: Aggregation) -> (Self, Vec<ObservabilityError>) {
        let selected = resources.map(|_, resource| resource.is_some());
        let (spans, trace_error) = partial(exporter(selected, Signal::Traces, || SpanExporter::builder().with_http().with_timeout(timeout).build()));
        let (metrics, metric_error) = partial(exporter(selected, Signal::Metrics, || {
            let builder = MetricExporter::builder().with_http().with_timeout(timeout);
            match temporality {
                Some(temporality) => builder.with_temporality(temporality),
                None => builder,
            }
            .build()
        }));
        let (records, log_error) = partial(exporter(selected, Signal::Logs, || LogExporter::builder().with_http().with_timeout(timeout).build()));
        let resource = |signal| resources[signal].cloned().unwrap_or_else(|| Resource::builder_empty().build());
        (
            Self::new(resource, spans.map(|exporter| BatchSpanProcessor::builder(exporter).build()), metrics.map(|exporter| (exporter, histogram)), records),
            [trace_error, metric_error, log_error].into_iter().flatten().collect(),
        )
    }

    pub fn record_span<A>(&self, scope: InstrumentationScope, name: &'static str, started: SystemTime, elapsed: Duration, error: Option<&str>, attributes: impl FnOnce() -> A)
    where A: IntoIterator<Item = KeyValue> {
        started.checked_add(elapsed).filter(|_| self.export_traces).map_or((), |ended| {
            let tracer = self.tracer.tracer_with_scope(scope);
            let mut span = tracer.span_builder(name).with_start_time(started).with_attributes(attributes()).start(&tracer);
            error.into_iter().for_each(|message| span.set_status(Status::error(message.to_owned())));
            span.end_with_timestamp(ended);
        })
    }

    #[must_use]
    pub fn layer<S>(&self, targets: Option<Targets>) -> impl Layer<S> + Send + Sync + 'static
    where S: Subscriber + for<'span> LookupSpan<'span> + Send + Sync {
        let targets = targets.unwrap_or_else(|| {
            Targets::new()
                .with_default(LevelFilter::TRACE)
                .with_targets(["h2", "hyper", "mio", "reqwest", "rustls", "tonic", "tower", "want"].map(|target| (target, LevelFilter::WARN)))
                .with_target("tower_http", LevelFilter::TRACE)
        });
        let exported = filter_fn(move |metadata| !metadata.target().starts_with(SDK) && targets.would_enable(metadata.target(), metadata.level()));
        let tracer = self.tracer.tracer_with_scope(spans::scope(env!("CARGO_PKG_NAME")));
        let spans = tracing_opentelemetry::layer().with_tracer(tracer).with_filter(filter_fn(|metadata| metadata.is_span() || *metadata.level() <= Level::WARN));
        spans.and_then(self.logger.as_ref().map(OpenTelemetryTracingBridge::new)).with_filter(exported)
    }

    #[expect(clippy::disallowed_methods, reason = "Synchronous shutdown uses the real deadline even when the Tokio clock is paused")]
    pub fn shutdown(&self, limit: Duration) -> Result<(), NEVec<ObservabilityError>> {
        fn start<P>(provider: P, remaining: impl FnOnce() -> Duration + Send + 'static, stop: fn(&P, Duration) -> OTelSdkResult) -> std::io::Result<oneshot::Receiver<OTelSdkResult>>
        where P: Send + 'static {
            let (sent, stopped) = oneshot::channel();
            thread::Builder::new()
                .spawn(move || {
                    let outcome = stop(&provider, remaining());
                    drop(provider);
                    sent.send(outcome)
                        .unwrap_or_else(|SendError(result)| result.unwrap_or_else(|source| tracing::debug!(target: SDK, error = %Report::new(&source), "provider shutdown failed after deadline")));
                })
                .map(|_| stopped)
        }
        let started = Instant::now();
        let remaining = move || limit.saturating_sub(started.elapsed());
        let shutdowns = enum_map! {
            Signal::Traces => self.export_traces.then(|| start(self.tracer.clone(), remaining, SdkTracerProvider::shutdown_with_timeout)),
            Signal::Metrics => self.meter.as_ref().map(|meter| start(meter.clone(), remaining, SdkMeterProvider::shutdown_with_timeout)),
            Signal::Logs => self.logger.as_ref().map(|logger| start(logger.clone(), remaining, SdkLoggerProvider::shutdown_with_timeout)),
        };
        shutdowns
            .into_iter()
            .filter_map(|(signal, spawned)| Some((signal, spawned?)))
            .map(|(signal, spawned)| {
                let stopped = spawned.map_err(|source| ObservabilityError::Thread { signal, source })?;
                match stopped.recv_timeout(remaining()) {
                    Ok(outcome) => outcome,
                    Err(RecvTimeoutError::Timeout(_)) => Err(OTelSdkError::Timeout(limit)),
                    Err(RecvTimeoutError::Disconnected) => Err(OTelSdkError::InternalFailure(format!("{signal} shutdown thread panicked"))),
                }
                .map_err(|source| ObservabilityError::Provider { signal, source })
            })
            .collect::<Validated<(), _>>()
            .ok()
    }
}

#[derive(Clone, Copy, Debug)]
pub struct Fatal;

impl LogProcessor for Fatal {
    fn emit(&self, data: &mut SdkLogRecord, _: &InstrumentationScope) {
        (data.event_name() == Some(PANIC)).then(|| {
            data.set_severity_number(Severity::Fatal);
            data.set_severity_text(Severity::Fatal.name());
        });
    }

    fn force_flush(&self) -> OTelSdkResult { Ok(()) }

    fn shutdown_with_timeout(&self, _: Duration) -> OTelSdkResult { Ok(()) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn exporter<B>(selected: EnumMap<Signal, bool>, signal: Signal, build: impl FnOnce() -> Result<B, ExporterBuildError>) -> Result<Option<B>, ObservabilityError> {
    selected[signal].then(build).transpose().map_err(|source| ObservabilityError::Exporter { signal, source })
}

fn partial<B>(exporter: Result<Option<B>, ObservabilityError>) -> (Option<B>, Option<ObservabilityError>) { exporter.map_or_else(|error| (None, Some(error)), |built| (built, None)) }

#[must_use]
pub fn resource(exported: EnumMap<Signal, bool>, attributes: impl IntoIterator<Item = KeyValue>) -> ResourceBuilder {
    let program = Resource::builder_empty().with_schema_url(attributes, SCHEMA_URL);
    let described = if exported.as_slice().contains(&true) {
        program
            .with_detectors(&[
                Box::new(ServiceInstanceIdResourceDetector),
                Box::new(TelemetryResourceDetector),
                Box::new(OsResourceDetector),
                Box::new(HostResourceDetector::default()),
                Box::new(ContainerResourceDetector),
            ])
            .with_attributes(ProcessResourceDetector.detect().iter().filter(|&(key, _)| key.as_str() != PROCESS_COMMAND_ARGS).map(|(key, value)| KeyValue::new(key.clone(), value.clone())))
    } else {
        program
    };
    described.with_detector(Box::new(EnvResourceDetector::new()))
}

#[must_use]
pub fn diagnostics<S>() -> impl Filter<S> + Send + Sync + 'static
where S: 'static {
    let seen = Mutex::new(HashSet::new());
    dynamic_filter_fn(move |metadata, _| !metadata.target().starts_with(SDK) || seen.lock().insert(metadata.callsite()))
}
