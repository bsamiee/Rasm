use core::error::Error;
use core::fmt::{self, Write as _};
use core::future::ready;
use core::net::Ipv4Addr;
use core::{iter, mem};
use std::collections::HashMap;
use std::error::Report;
use std::sync::nonpoison::Mutex;
use std::sync::{Arc, LazyLock};
use std::{io, process};

use itertools::{Itertools as _, iproduct};
use opentelemetry::logs::Severity;
use opentelemetry::metrics::{Histogram, MeterProvider as _};
use opentelemetry::propagation::{TextMapCompositePropagator, TextMapPropagator as _};
use opentelemetry::trace::{SpanContext, SpanId, TraceContextExt as _, TraceFlags, TraceId, TraceState};
use opentelemetry::{Context, InstrumentationScope, KeyValue, StringValue, global};
use opentelemetry_otlp::{LogExporter, MetricExporter};
use opentelemetry_proto::tonic::collector::trace::v1::ExportTraceServiceRequest;
use opentelemetry_proto::tonic::common::v1::{self, any_value};
use opentelemetry_proto::tonic::trace::v1::Span;
use opentelemetry_proto::transform::common::tonic::ResourceAttributesWithSchema;
use opentelemetry_proto::transform::trace::tonic::group_spans_by_resource_and_scope;
use opentelemetry_sdk::Resource;
use opentelemetry_sdk::error::{OTelSdkError, OTelSdkResult};
use opentelemetry_sdk::metrics::{ManualReader, SdkMeterProvider};
use opentelemetry_sdk::propagation::{BaggagePropagator, TraceContextPropagator};
use opentelemetry_sdk::trace::{OTEL_BSP_MAX_QUEUE_SIZE_DEFAULT, SdkTracerProvider, SpanData, SpanExporter};
use opentelemetry_semantic_conventions::SCHEMA_URL;
use opentelemetry_semantic_conventions::attribute::{ERROR_TYPE, RPC_METHOD, RPC_RESPONSE_STATUS_CODE, SERVICE_NAME};
use opentelemetry_semantic_conventions::metric::RPC_SERVER_CALL_DURATION;
use prost::Message as _;
use rand::rngs::ChaCha8Rng;
use rand::{RngExt as _, SeedableRng as _};
use rasm_bench::{Case, Id, Refuse as _, Refused, Size, decoded, digest, must};
use rasm_telemetry::Call;
use rasm_telemetry::export::Providers;
use rasm_telemetry::logs::Json;
use serde::{Deserialize, Serialize};
use strum::{IntoStaticStr, VariantArray};
use tracing::{Dispatch, dispatcher, field};
use tracing_subscriber::layer::SubscriberExt as _;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Outcome {
    Completed,
    Failed,
}

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Spans {
    Plain,
    Warned,
}

impl Spans {
    fn emit(self, sequence: u64) {
        let span = tracing::info_span!(target: SCOPE, OPERATION, sequence, route = ROUTE);
        match self {
            Self::Plain => drop(span),
            Self::Warned => span.in_scope(|| tracing::warn!(target: SCOPE, message = %WARNING, bytes = sequence + PAYLOAD)),
        }
    }
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const SCOPE: &str = "benchmark::runtime";
const SERVICE: &str = "renderer";
const OPERATION: &str = "delivery";
const METHOD: &str = "render";
const STATUS: &str = "OK";
const COMPLETED: &str = "request completed";
const FAILED: &str = "request failed";
const WARNING: &str = "slow export";
const ROUTE: &str = "/駅/section?label=\"北\"\n";
const PAYLOAD: u64 = 4096;

static RESOURCE: LazyLock<Resource> = LazyLock::new(|| Resource::builder_empty().with_attribute(KeyValue::new(SERVICE_NAME, SERVICE)).build());

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Deserialize, Serialize)]
#[serde(untagged, deny_unknown_fields)]
enum LoggedFields {
    Completed {
        sequence: u32,
        cached: bool,
        route: String,
        peer: Ipv4Addr,
    },
    Failed {
        sequence: u32,
        #[serde(rename = "code.file.path")]
        file: String,
        error: String,
        #[serde(rename = "code.line.number", skip_serializing)]
        _line: u64,
        #[serde(rename = "exception.stacktrace", skip_serializing)]
        stacktrace: String,
    },
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct LoggedResource {
    #[serde(rename = "service.name")]
    service: String,
    #[serde(rename = "process.pid")]
    pid: u32,
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Recorded {
    attributes: LoggedFields,
    severity_text: String,
    severity_number: u8,
    body: String,
    scope: String,
    #[serde(rename = "timestamp", skip_serializing)]
    _timestamp: String,
    #[serde(skip_serializing)]
    resource: LoggedResource,
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
#[error("request {sequence} failed")]
struct Failure {
    sequence: u32,
    source: io::Error,
}

impl Failure {
    fn new(sequence: u32) -> Self { Self { sequence, source: io::ErrorKind::TimedOut.into() } }
}

// --- [SERVICES] ------------------------------------------------------------------------

#[derive(Default)]
struct Sink(Mutex<Vec<u8>>);

impl io::Write for &Sink {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> { io::Write::write(&mut *self.0.lock(), buf) }

    fn flush(&mut self) -> io::Result<()> { Ok(()) }
}

#[derive(Debug, Default)]
struct Wire {
    resource: ResourceAttributesWithSchema,
    batches: Arc<Mutex<Vec<Vec<u8>>>>,
}

impl SpanExporter for Wire {
    fn export(&self, batch: Vec<SpanData>) -> impl Future<Output = OTelSdkResult> + Send {
        let request = ExportTraceServiceRequest { resource_spans: group_spans_by_resource_and_scope(batch, &self.resource) };
        let encoded = request.encode_to_vec();
        self.batches.lock().push(encoded);
        ready(Ok(()))
    }

    fn set_resource(&mut self, resource: &Resource) { self.resource = resource.into(); }
}

struct Pipeline {
    dispatch: Dispatch,
    tracer: SdkTracerProvider,
    batches: Arc<Mutex<Vec<Vec<u8>>>>,
}

impl Pipeline {
    fn new() -> Self {
        let wire = Wire::default();
        let batches = wire.batches.clone();
        let providers = Providers::new(&RESOURCE, Some(wire), None::<MetricExporter>, None::<LogExporter>);
        Self { dispatch: Dispatch::new(tracing_subscriber::registry().with(providers.layer())), tracer: providers.tracer, batches }
    }

    fn export<T>(&self, items: &[T], each: impl Fn(&T)) -> Result<Vec<Vec<u8>>, OTelSdkError> {
        let flushed = dispatcher::with_default(&self.dispatch, || {
            items.chunks(OTEL_BSP_MAX_QUEUE_SIZE_DEFAULT).try_for_each(|burst| {
                burst.iter().for_each(&each);
                self.tracer.force_flush()
            })
        });
        let batches = mem::take(&mut *self.batches.lock());
        flushed.map(|()| batches)
    }
}

struct Logged {
    dispatch: Dispatch,
    sink: Arc<Sink>,
    outcome: Outcome,
    events: u32,
}

struct Batched {
    pipeline: Pipeline,
    spans: Spans,
    sequences: Vec<u64>,
}

struct Requested {
    duration: Histogram<f64>,
    carriers: Vec<HashMap<String, String>>,
    parents: Vec<([u8; 16], [u8; 8])>,
    pipeline: Pipeline,
    _meter: SdkMeterProvider,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn attribute<'span>(attributes: &'span [v1::KeyValue], key: &str) -> Option<&'span any_value::Value> {
    attributes.iter().find(|entry| entry.key == key).and_then(|entry| entry.value.as_ref()?.value.as_ref())
}

fn integer(attributes: &[v1::KeyValue], key: &str) -> Option<u64> {
    match attribute(attributes, key) {
        Some(&any_value::Value::IntValue(value)) => u64::try_from(value).ok(),
        _ => None,
    }
}

fn displayed(text: &str, shown: impl fmt::Display) -> bool {
    struct Remaining<'text>(&'text str);

    impl fmt::Write for Remaining<'_> {
        fn write_str(&mut self, s: &str) -> fmt::Result {
            self.0 = self.0.strip_prefix(s).ok_or(fmt::Error)?;
            Ok(())
        }
    }

    let mut remaining = Remaining(text);
    write!(remaining, "{shown}").is_ok() && remaining.0.is_empty()
}

fn exported_spans(batches: &[Vec<u8>], name: &'static str) -> impl Iterator<Item = Result<Span, Refused>> {
    batches
        .iter()
        .map(|batch| ExportTraceServiceRequest::decode(batch.as_slice()).or_refuse("OTLP batch decodes").map(|request| request.resource_spans))
        .flatten_ok()
        .map(|decoded| {
            let resource = decoded?;
            let described =
                resource.resource.as_ref().is_some_and(|described| matches!(attribute(&described.attributes, SERVICE_NAME), Some(any_value::Value::StringValue(service)) if service == SERVICE));
            Refused::unless(described, "service resource of each batch").map(|()| resource.scope_spans.into_iter().flat_map(|scope| scope.spans))
        })
        .flatten_ok()
        .map(move |decoded| {
            let span = decoded?;
            Refused::unless(
                span.name == name
                    && span.trace_id.as_array().is_some_and(|&trace| TraceId::from_bytes(trace) != TraceId::INVALID)
                    && span.span_id.as_array().is_some_and(|&id| SpanId::from_bytes(id) != SpanId::INVALID)
                    && span.start_time_unix_nano > 0
                    && span.end_time_unix_nano >= span.start_time_unix_nano
                    && (span.dropped_attributes_count, span.dropped_events_count, span.dropped_links_count) == (0, 0, 0),
                "span name, ids, times, and counts",
            )
            .map(|()| span)
        })
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub(crate) fn cases() -> impl Iterator<Item = Case> {
    Case::new(
        iproduct!(Outcome::VARIANTS, [128_u32, 32_768]),
        |(&outcome, events)| Id::new("json-event", outcome.into(), Size::new(u64::from(events), "events")),
        |(&outcome, events)| {
            let (sink, json) = (Arc::new(Sink::default()), Json::new(|key| (key.as_str() == SERVICE_NAME).then_some(SERVICE.into())));
            Logged { dispatch: Dispatch::new(tracing_subscriber::registry().with(json.layer(sink.clone()))), sink, outcome, events }
        },
        |logged| {
            let _dispatching = dispatcher::set_default(&logged.dispatch);
            (0..logged.events).for_each(|sequence| match logged.outcome {
                Outcome::Completed => tracing::info!(target: SCOPE, message = %COMPLETED, sequence, cached = sequence.is_multiple_of(2), route = ROUTE, peer = %Ipv4Addr::from_bits(sequence)),
                Outcome::Failed => tracing::warn!(target: SCOPE, message = %FAILED, sequence, error = &Failure::new(sequence) as &(dyn Error + 'static)),
            });
            mem::take(&mut *logged.sink.0.lock())
        },
        |logged, written| {
            let pid = process::id();
            written
                .split(|&byte| byte == b'\n')
                .filter(|line| !line.is_empty())
                .zip_longest(0..logged.events)
                .map(|pair| {
                    let (line, sequence) = pair.both().or_refuse("one record per event")?;
                    let record: Recorded = decoded(line, "record decodes")?;
                    let (severity, body, valid) = match (logged.outcome, &record.attributes) {
                        (Outcome::Completed, LoggedFields::Completed { sequence: actual, cached, route, peer }) =>
                            Ok((Severity::Info, COMPLETED, (*actual, *cached, route.as_str(), *peer) == (sequence, sequence.is_multiple_of(2), ROUTE, Ipv4Addr::from_bits(sequence)))),
                        (Outcome::Failed, LoggedFields::Failed { sequence: actual, file, error, stacktrace, .. }) => {
                            let failure = Failure::new(sequence);
                            let report = Report::new(&failure).pretty(true).show_backtrace(true);
                            Ok((Severity::Warn, FAILED, *actual == sequence && file == file!() && displayed(error, &failure) && displayed(stacktrace, report)))
                        }
                        (Outcome::Completed, LoggedFields::Failed { .. }) | (Outcome::Failed, LoggedFields::Completed { .. }) => Err(Refused::from("fields match the event outcome")),
                    }?;
                    Refused::unless(
                        valid
                            && (record.severity_text.as_str(), record.severity_number, record.body.as_str(), record.scope.as_str(), record.resource.service.as_str(), record.resource.pid)
                                == (severity.name(), severity as u8, body, SCOPE, SERVICE, pid),
                        "each record holds its event's severity, body, scope, location, attributes, and resource",
                    )?;
                    serde_json::to_vec(&record).or_refuse("record encodes")
                })
                .process_results(|encoded| digest(encoded))
        },
    )
    .chain(
        Case::new(
            iproduct!(Spans::VARIANTS, [256, 65_536]),
            |(&spans, count)| Id::new("otlp-batch", spans.into(), Size::new(count, "spans")),
            |(&spans, count)| Batched { pipeline: Pipeline::new(), spans, sequences: (0..count).collect() },
            |batched| batched.pipeline.export(&batched.sequences, |&sequence| batched.spans.emit(sequence)),
            |batched, flushed| {
                let mut unseen = vec![true; batched.sequences.len()];
                exported_spans(flushed.as_ref().or_refuse("span batches flush")?, OPERATION).try_for_each(|span| {
                    let span = span?;
                    Refused::unless(matches!(attribute(&span.attributes, "route"), Some(any_value::Value::StringValue(route)) if route == ROUTE), "route attribute")?;
                    let sequence = integer(&span.attributes, "sequence").or_refuse("sequence attribute")?;
                    let events = span.events.iter().map(|event| (event.name.as_str(), integer(&event.attributes, "bytes")));
                    let expected = match batched.spans {
                        Spans::Plain => None,
                        Spans::Warned => Some((WARNING, Some(sequence + PAYLOAD))),
                    };
                    Refused::unless(events.eq(expected), "span events")?;
                    let index = usize::try_from(sequence).or_refuse("sequence index")?;
                    Refused::unless(unseen.get_mut(index).is_some_and(mem::take), "every sequence exported once")
                })?;
                Refused::unless(!unseen.contains(&true), "one exported span per emitted span")?;
                Ok(digest(batched.sequences.iter().copied().map(u64::to_le_bytes)))
            },
        )
        .map(Case::pooled),
    )
    .chain(
        Case::new(
            [512, 65_536],
            |calls| Id::new("request-span", "default", Size::new(calls, "calls")),
            |calls| {
                let propagation = TraceContextPropagator::new();
                global::set_text_map_propagator(TextMapCompositePropagator::new(vec![Box::new(propagation.clone()), Box::new(BaggagePropagator::new())]));
                let meter = SdkMeterProvider::builder().with_resource(RESOURCE.clone()).with_reader(ManualReader::default()).build();
                let scope = InstrumentationScope::builder(env!("CARGO_PKG_NAME")).with_schema_url(SCHEMA_URL).build();
                let duration = meter
                    .meter_with_scope(scope)
                    .f64_histogram(RPC_SERVER_CALL_DURATION)
                    .with_unit("s")
                    .with_boundaries(vec![0.01, 0.02, 0.05, 0.1, 0.2, 0.5, 1.0, 2.0, 5.0, 10.0, 30.0, 60.0, 120.0, 300.0])
                    .build();
                let mut random = ChaCha8Rng::seed_from_u64(0x7472_6163_6570_6172);
                let (carriers, mut parents): (Vec<_>, Vec<_>) = iter::repeat_with(|| {
                    let (trace, parent) = (random.random_range(1..=u128::MAX).to_be_bytes(), random.random_range(1..=u64::MAX).to_be_bytes());
                    let span = SpanContext::new(TraceId::from_bytes(trace), SpanId::from_bytes(parent), TraceFlags::SAMPLED, true, TraceState::NONE);
                    let mut carrier = HashMap::new();
                    propagation.inject_context(&Context::new().with_remote_span_context(span), &mut carrier);
                    carrier.retain(|_, value| !value.is_empty());
                    (carrier, (trace, parent))
                })
                .take(must(usize::try_from(calls)))
                .unzip();
                parents.sort_unstable();
                Requested { duration, carriers, parents, pipeline: Pipeline::new(), _meter: meter }
            },
            |requested| {
                requested.pipeline.export(&requested.carriers, |carrier| {
                    Call::start(tracing::info_span!(target: SCOPE, METHOD, { RPC_RESPONSE_STATUS_CODE } = field::Empty, { ERROR_TYPE } = field::Empty), Some(carrier), [KeyValue::new(
                        RPC_METHOD, METHOD,
                    )])
                    .finish(&requested.duration, Some(StringValue::from(STATUS)), None);
                })
            },
            |requested, flushed| {
                let parents = exported_spans(flushed.as_ref().or_refuse("request spans flush")?, METHOD)
                    .map(|span| -> Result<_, Refused> {
                        let span = span?;
                        let answered = matches!(attribute(&span.attributes, RPC_RESPONSE_STATUS_CODE), Some(any_value::Value::StringValue(code)) if code == STATUS)
                            && attribute(&span.attributes, ERROR_TYPE).is_none();
                        Refused::unless(answered, "response status and no error type")?;
                        Ok((*span.trace_id.as_array().or_refuse("trace ID width")?, *span.parent_span_id.as_array().or_refuse("parent span ID width")?))
                    })
                    .process_results(|parents| parents.sorted_unstable().collect::<Vec<_>>())?;
                Refused::unless(parents == requested.parents, "each request span carries its carrier's trace and parent span")?;
                Ok(digest(parents.iter().flat_map(|(trace, parent)| [trace.as_slice(), parent.as_slice()])))
            },
        )
        .map(Case::pooled),
    )
}
