use core::error::Error;
use core::future::ready;
use core::net::Ipv4Addr;
use core::time::Duration;
use core::{iter, mem};
use std::collections::HashMap;
use std::sync::Arc;
use std::sync::nonpoison::Mutex;
use std::{io, process};

use itertools::{Itertools as _, iproduct};
use opentelemetry::logs::Severity;
use opentelemetry::metrics::Histogram;
use opentelemetry::propagation::TextMapCompositePropagator;
use opentelemetry::{KeyValue, StringValue, global};
use opentelemetry_otlp::LogExporter;
use opentelemetry_proto::tonic::collector::trace::v1::ExportTraceServiceRequest;
use opentelemetry_proto::tonic::common::v1::{self, any_value};
use opentelemetry_proto::tonic::trace::v1::Span;
use opentelemetry_proto::transform::common::tonic::ResourceAttributesWithSchema;
use opentelemetry_proto::transform::trace::tonic::group_spans_by_resource_and_scope;
use opentelemetry_sdk::Resource;
use opentelemetry_sdk::error::{OTelSdkError, OTelSdkResult};
use opentelemetry_sdk::metrics::Temporality;
use opentelemetry_sdk::metrics::data::ResourceMetrics;
use opentelemetry_sdk::metrics::exporter::PushMetricExporter;
use opentelemetry_sdk::propagation::{BaggagePropagator, TraceContextPropagator};
use opentelemetry_sdk::trace::{OTEL_BSP_MAX_QUEUE_SIZE_DEFAULT, SpanData, SpanExporter};
use opentelemetry_semantic_conventions::attribute::{CODE_FILE_PATH, CODE_LINE_NUMBER, ERROR_TYPE, EXCEPTION_STACKTRACE, PROCESS_PID, RPC_METHOD, RPC_RESPONSE_STATUS_CODE, SERVICE_NAME};
use opentelemetry_semantic_conventions::metric::RPC_SERVER_CALL_DURATION;
use prost::Message as _;
use rand::rngs::ChaCha8Rng;
use rand::{RngExt as _, SeedableRng as _};
use rasm_bench::{Case, Id, Refuse as _, Refused, Size, Throughput, decoded, digest, must};
use rasm_telemetry::Call;
use rasm_telemetry::export::Providers;
use rasm_telemetry::logs::Json;
use serde_json::{Map, Value, json};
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

impl Outcome {
    fn emit(self, sequence: u32) {
        match self {
            Self::Completed => tracing::info!(target: SCOPE, sequence, cached = sequence.is_multiple_of(2), route = ROUTE, peer = %Ipv4Addr::from_bits(sequence), "{COMPLETED}"),
            Self::Failed => tracing::warn!(target: SCOPE, sequence, error = &Failure::new(sequence) as &(dyn Error + 'static), "{FAILED}"),
        }
    }

    fn located(self, sequence: u32, line: Option<Value>, trace: Option<Value>) -> bool {
        let failure = Failure::new(sequence);
        match (self, line, trace) {
            (Self::Completed, None, None) => true,
            (Self::Failed, Some(line), Some(Value::String(trace))) => line.is_u64() && trace.contains(&failure.to_string()) && trace.contains(&failure.source.to_string()),
            (Self::Completed | Self::Failed, _, _) => false,
        }
    }

    fn expected(self, sequence: u32) -> Value {
        let (severity, body, attributes) = match self {
            Self::Completed => (Severity::Info, COMPLETED, json!({"sequence": sequence, "cached": sequence.is_multiple_of(2), "route": ROUTE, "peer": Ipv4Addr::from_bits(sequence).to_string()})),
            Self::Failed => (Severity::Warn, FAILED, json!({"sequence": sequence, "error": Failure::new(sequence).to_string(), CODE_FILE_PATH: file!()})),
        };
        json!({"severity_text": severity.name(), "severity_number": severity as u8, "body": body, "scope": SCOPE, "attributes": attributes})
    }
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
            Self::Warned => span.in_scope(|| tracing::warn!(target: SCOPE, bytes = sequence + u64::from(PAYLOAD), "{WARNING}")),
        }
    }

    fn events(self, sequence: u64) -> Vec<(&'static str, Option<u64>)> {
        match self {
            Self::Plain => Vec::new(),
            Self::Warned => vec![(WARNING, Some(sequence + u64::from(PAYLOAD)))],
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
const PAYLOAD: u16 = 4096;
const SEED: u64 = 0x7472_6163_6570_6172;
const BOUNDARIES: [f64; 14] = [0.01, 0.02, 0.05, 0.1, 0.2, 0.5, 1.0, 2.0, 5.0, 10.0, 30.0, 60.0, 120.0, 300.0];
const EVENTS: [u32; 2] = [128, 32_768];
const SPANS: [u64; 2] = [256, 65_536];
const CALLS: [u64; 2] = [512, 65_536];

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

#[derive(Clone, Default)]
struct Sink(Arc<Mutex<Vec<u8>>>);

impl io::Write for Sink {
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
        self.batches.lock().push(ExportTraceServiceRequest { resource_spans: group_spans_by_resource_and_scope(batch, &self.resource) }.encode_to_vec());
        ready(Ok(()))
    }

    fn set_resource(&mut self, resource: &Resource) { self.resource = resource.into(); }
}

impl PushMetricExporter for Wire {
    fn export(&self, _: &ResourceMetrics) -> impl Future<Output = OTelSdkResult> + Send { ready(Ok(())) }

    fn force_flush(&self) -> OTelSdkResult { Ok(()) }

    fn shutdown_with_timeout(&self, _: Duration) -> OTelSdkResult { Ok(()) }

    fn temporality(&self) -> Temporality { Temporality::default() }
}

struct Pipeline {
    dispatch: Dispatch,
    providers: Providers,
    batches: Arc<Mutex<Vec<Vec<u8>>>>,
}

impl Pipeline {
    fn new() -> Self {
        let wire = Wire::default();
        let batches = Arc::clone(&wire.batches);
        let providers = Providers::new(&Resource::builder_empty().with_attribute(KeyValue::new(SERVICE_NAME, SERVICE)).build(), Some(wire), Some(Wire::default()), None::<LogExporter>);
        Self { dispatch: Dispatch::new(tracing_subscriber::registry().with(providers.layer())), providers, batches }
    }

    fn exported<T>(&self, items: &[T], each: impl Fn(&T)) -> Result<Vec<Vec<u8>>, OTelSdkError> {
        dispatcher::with_default(&self.dispatch, || {
            items.chunks(OTEL_BSP_MAX_QUEUE_SIZE_DEFAULT).try_for_each(|burst| {
                burst.iter().for_each(&each);
                self.providers.tracer.force_flush()
            })
        })
        .map(|()| mem::take(&mut *self.batches.lock()))
    }
}

struct Logged {
    dispatch: Dispatch,
    sink: Sink,
    outcome: Outcome,
    events: u32,
}

impl Logged {
    fn new(outcome: Outcome, events: u32) -> Self {
        let (sink, json) = (Sink::default(), Json::new(|key| (key.as_str() == SERVICE_NAME).then(|| SERVICE.into())));
        let writer = sink.clone();
        Self { dispatch: Dispatch::new(tracing_subscriber::registry().with(json.layer(move || writer.clone()))), sink, outcome, events }
    }
}

struct Batched {
    pipeline: Pipeline,
    spans: Spans,
    sequences: Vec<u64>,
}

struct Requested {
    duration: Histogram<f64>,
    carriers: Vec<HashMap<String, String>>,
    parents: Vec<(Vec<u8>, Vec<u8>)>,
    pipeline: Pipeline,
}

impl Requested {
    fn new(calls: u64) -> Self {
        let pipeline = Pipeline::new();
        global::set_text_map_propagator(TextMapCompositePropagator::new(vec![Box::new(TraceContextPropagator::new()), Box::new(BaggagePropagator::new())]));
        pipeline.providers.meter.iter().cloned().for_each(global::set_meter_provider);
        let mut random = ChaCha8Rng::seed_from_u64(SEED);
        let parents = iter::repeat_with(|| (random.random_range(1..=u128::MAX), random.random_range(1..=u64::MAX))).take(must(usize::try_from(calls))).collect::<Vec<_>>();
        Self {
            duration: rasm_telemetry::duration(env!("CARGO_PKG_NAME"), RPC_SERVER_CALL_DURATION, BOUNDARIES.to_vec()),
            carriers: parents.iter().map(|(trace, parent)| HashMap::from([("traceparent".to_owned(), format!("00-{trace:032x}-{parent:016x}-01"))])).collect(),
            parents: parents.into_iter().map(|(trace, parent)| (trace.to_be_bytes().to_vec(), parent.to_be_bytes().to_vec())).sorted_unstable().collect(),
            pipeline,
        }
    }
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

fn intact(span: &Span) -> bool {
    <&[u8; 16]>::try_from(span.trace_id.as_slice()).is_ok_and(|trace| *trace != [0; 16])
        && <&[u8; 8]>::try_from(span.span_id.as_slice()).is_ok_and(|id| *id != [0; 8])
        && span.start_time_unix_nano > 0
        && span.end_time_unix_nano >= span.start_time_unix_nano
        && span.dropped_attributes_count == 0
        && span.dropped_events_count == 0
        && span.dropped_links_count == 0
}

fn exported_spans(batches: &[Vec<u8>]) -> Result<Vec<Span>, Refused> {
    batches
        .iter()
        .map(|batch| ExportTraceServiceRequest::decode(batch.as_slice()).or_refuse("OTLP batch decodes").map(|request| request.resource_spans))
        .flatten_ok()
        .map(|resource| {
            resource.and_then(|resource| {
                let described =
                    resource.resource.as_ref().is_some_and(|described| matches!(attribute(&described.attributes, SERVICE_NAME), Some(any_value::Value::StringValue(name)) if name == SERVICE));
                Refused::unless(described, "service resource of each batch").map(|()| resource.scope_spans)
            })
        })
        .flatten_ok()
        .map_ok(|scoped| scoped.spans)
        .flatten_ok()
        .collect()
}

fn log(logged: &Logged) -> Vec<u8> {
    dispatcher::with_default(&logged.dispatch, || (0..logged.events).for_each(|sequence| logged.outcome.emit(sequence)));
    mem::take(&mut *logged.sink.0.lock())
}

fn recorded(logged: &Logged, written: &[u8]) -> Result<u64, Refused> {
    let records = Iterator::try_collect::<Vec<_>>(&mut written.split(|byte| *byte == b'\n').filter(|line| !line.is_empty()).map(|line| decoded::<Map<String, Value>>(line, "record decodes")))?;
    Refused::equal(records.len(), usize::try_from(logged.events).or_refuse("event count")?, "one record per event")?;
    let resource = json!({SERVICE_NAME: SERVICE, PROCESS_PID: process::id()});
    records
        .into_iter()
        .zip(0_u32..)
        .map(|(mut record, sequence)| {
            let (stamped, described) = (record.remove("timestamp").is_some_and(|stamp| stamp.is_string()), record.remove("resource").is_some_and(|held| held == resource));
            let attributes = record.get_mut("attributes").and_then(Value::as_object_mut).or_refuse("record attributes")?;
            let located = logged.outcome.located(sequence, attributes.remove(CODE_LINE_NUMBER), attributes.remove(EXCEPTION_STACKTRACE));
            let record = Value::Object(record);
            Refused::unless(stamped && described && located && record == logged.outcome.expected(sequence), "each record holds its event's severity, body, scope, location, attributes, and resource")
                .map(|()| record.to_string())
        })
        .process_results(|records| digest(records))
}

fn batch(batched: &Batched) -> Result<Vec<Vec<u8>>, OTelSdkError> { batched.pipeline.exported(&batched.sequences, |&sequence| batched.spans.emit(sequence)) }

fn delivered(batched: &Batched, flushed: &Result<Vec<Vec<u8>>, OTelSdkError>) -> Result<u64, Refused> {
    let spans = exported_spans(flushed.as_ref().or_refuse("span batches flush")?)?;
    Refused::equal(spans.len(), batched.sequences.len(), "one exported span per emitted span")?;
    let sequences = spans
        .iter()
        .map(|span| {
            Refused::unless(intact(span) && span.name == OPERATION, "span name, ids, times, and counts")?;
            Refused::unless(matches!(attribute(&span.attributes, "route"), Some(any_value::Value::StringValue(route)) if route == ROUTE), "route attribute")?;
            let sequence = integer(&span.attributes, "sequence").or_refuse("sequence attribute")?;
            let events = span.events.iter().map(|event| (event.name.as_str(), integer(&event.attributes, "bytes"))).collect::<Vec<_>>();
            Refused::unless(events == batched.spans.events(sequence), "span events").map(|()| sequence)
        })
        .process_results(|sequences| sequences.sorted_unstable().collect::<Vec<_>>())?;
    Refused::unless(sequences == batched.sequences, "every sequence exported once").map(|()| digest(sequences.iter().map(|sequence| sequence.to_le_bytes())))
}

fn request(requested: &Requested) -> Result<Vec<Vec<u8>>, OTelSdkError> {
    requested.pipeline.exported(&requested.carriers, |carrier| {
        Call::start(tracing::info_span!(target: SCOPE, METHOD, { RPC_RESPONSE_STATUS_CODE } = field::Empty, { ERROR_TYPE } = field::Empty), Some(carrier), [KeyValue::new(RPC_METHOD, METHOD)]).finish(
            &requested.duration,
            Some(StringValue::from(STATUS)),
            None,
        )
    })
}

fn propagated(requested: &Requested, flushed: &Result<Vec<Vec<u8>>, OTelSdkError>) -> Result<u64, Refused> {
    let parents = exported_spans(flushed.as_ref().or_refuse("request spans flush")?)?
        .into_iter()
        .map(|span| {
            Refused::unless(intact(&span) && span.name == METHOD, "span name, ids, times, and counts")?;
            let answered =
                matches!(attribute(&span.attributes, RPC_RESPONSE_STATUS_CODE), Some(any_value::Value::StringValue(code)) if code == STATUS) && attribute(&span.attributes, ERROR_TYPE).is_none();
            Refused::unless(answered, "response status and no error type").map(|()| (span.trace_id, span.parent_span_id))
        })
        .process_results(|parents| parents.sorted_unstable().collect::<Vec<_>>())?;
    Refused::unless(parents == requested.parents, "each request span carries its carrier's trace and parent span").map(|()| digest(parents.iter().flat_map(|(trace, parent)| [trace, parent])))
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub(crate) fn cases() -> impl Iterator<Item = Case> {
    let records = iproduct!(Outcome::VARIANTS, EVENTS).map(|(&outcome, events)| {
        Case::new(
            Id::new("json-event", outcome.into(), Size::new(u64::from(events), "events")),
            Throughput::Elements(u64::from(events)),
            move || Logged::new(outcome, events),
            log,
            |logged, written| recorded(logged, written),
        )
        .concurrent()
    });
    let batches = iproduct!(Spans::VARIANTS, SPANS).map(|(&spans, count)| {
        Case::new(
            Id::new("otlp-batch", spans.into(), Size::new(count, "spans")),
            Throughput::Elements(count),
            move || Batched { pipeline: Pipeline::new(), spans, sequences: (0..count).collect() },
            batch,
            delivered,
        )
        .pooled()
    });
    let requests = CALLS
        .into_iter()
        .map(|calls| Case::new(Id::new("request-span", "default", Size::new(calls, "calls")), Throughput::Elements(calls), move || Requested::new(calls), request, propagated).pooled());
    records.chain(batches).chain(requests)
}
