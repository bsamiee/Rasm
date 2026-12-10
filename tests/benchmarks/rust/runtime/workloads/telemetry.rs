use core::cell::Cell;
use core::future::ready;
use core::hint::black_box;
use std::io;
use std::sync::Arc;
use std::sync::nonpoison::Mutex;

use criterion::Throughput;
use opentelemetry::KeyValue;
use opentelemetry_otlp::{LogExporter, MetricExporter};
use opentelemetry_proto::tonic::collector::trace::v1::ExportTraceServiceRequest;
use opentelemetry_proto::tonic::common::v1::any_value::Value as ProtoValue;
use opentelemetry_proto::transform::common::tonic::ResourceAttributesWithSchema;
use opentelemetry_proto::transform::trace::tonic::group_spans_by_resource_and_scope;
use opentelemetry_sdk::Resource;
use opentelemetry_sdk::error::OTelSdkResult;
use opentelemetry_sdk::trace::{SpanData, SpanExporter};
use prost::Message as _;
use rasm_telemetry::export::Providers;
use rasm_telemetry::logs::Json;
use serde::Deserialize;
use tracing::{Dispatch, dispatcher};
use tracing_subscriber::filter::{LevelFilter, Targets};
use tracing_subscriber::layer::{Layer as _, SubscriberExt as _};

use super::{AllocationGate, Case, Id, Outcome, Regime, Suite, fingerprint, invariant};

// --- [CONSTANTS] -----------------------------------------------------------------------

const BODY: &str = "request completed";
const SCOPE: &str = "benchmark::runtime";
const SERVICE: &str = "delivery";
const EASY_ROUTE: &str = "/sheets/export";
const HARD_ROUTE: &str = "/駅/section?label=\"北\"\n";
const EASY_BATCH: i64 = 128;
const HARD_BATCH: i64 = 1024;

// --- [MODELS] --------------------------------------------------------------------------

struct Disabled {
    count: u64,
    dispatch: Dispatch,
}

impl Disabled {
    fn new(count: u64) -> (Self, u64) {
        let json = Json::new(|_| None);
        let dispatch = Dispatch::new(tracing_subscriber::registry().with(json.layer(io::sink).with_filter(Targets::new().with_default(LevelFilter::INFO))));
        (Self { count, dispatch }, fingerprint(&(count, 0_u64)))
    }

    fn emit(&self) -> (u64, u64) {
        let evaluations = Cell::new(0_u64);
        let field = |sequence| {
            evaluations.set(evaluations.get() + 1);
            sequence
        };
        let disabled = dispatcher::with_default(&self.dispatch, || {
            (0..black_box(self.count))
                .map(|sequence| {
                    let span = tracing::debug_span!(target: SCOPE, "filtered operation", sequence = field(sequence));
                    tracing::debug!(target: SCOPE, sequence = field(sequence), "filtered event");
                    u64::from(span.is_disabled())
                })
                .sum()
        });
        (disabled, evaluations.get())
    }
}

#[derive(Debug, Deserialize, Hash)]
struct Attributes {
    sequence: u64,
    bytes: u64,
    cached: bool,
    route: String,
}

#[derive(Debug, Deserialize, Hash)]
struct LogResource {
    #[serde(rename = "service.name")]
    service: String,
}

#[derive(Debug, Deserialize, Hash)]
struct JsonRecord {
    body: String,
    scope: String,
    severity_number: u64,
    resource: LogResource,
    attributes: Attributes,
}

// --- [SERVICES] ------------------------------------------------------------------------

#[derive(Debug, Default, Clone)]
struct Capture(Arc<Mutex<Vec<u8>>>);

impl io::Write for Capture {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        self.0.lock().extend_from_slice(buf);
        Ok(buf.len())
    }

    fn flush(&mut self) -> io::Result<()> { Ok(()) }
}

struct Logs {
    dispatch: Dispatch,
    capture: Capture,
    count: u64,
    regime: Regime,
}

impl Logs {
    fn new(count: u64, regime: Regime) -> (Self, u64) {
        let hard = regime == Regime::Hard;
        let capture = Capture::default();
        let output = capture.clone();
        let json = Json::new(|key| (key.as_str() == "service.name").then(|| SERVICE.into()));
        let dispatch = Dispatch::new(tracing_subscriber::registry().with(json.layer(move || output.clone())));
        let expected = (0..count)
            .map(|sequence| JsonRecord {
                body: BODY.to_owned(),
                scope: SCOPE.to_owned(),
                severity_number: if hard { 13 } else { 9 },
                resource: LogResource { service: SERVICE.to_owned() },
                attributes: Attributes { sequence, bytes: 4096 + sequence, cached: sequence % 2 == 0, route: if hard { HARD_ROUTE } else { EASY_ROUTE }.to_owned() },
            })
            .collect::<Vec<_>>();
        (Self { dispatch, capture, count, regime }, fingerprint(&expected))
    }

    fn emit(&self) -> Vec<u8> {
        let emit: fn(u64) = match self.regime {
            Regime::Hard => |sequence| {
                let span = tracing::info_span!(target: SCOPE, "delivery", sequence);
                span.in_scope(|| tracing::warn!(target: SCOPE, sequence, bytes = 4096 + sequence, cached = sequence % 2 == 0, route = HARD_ROUTE, "request completed"));
            },
            Regime::Easy => |sequence| {
                tracing::info!(target: SCOPE, sequence, bytes = 4096 + sequence, cached = sequence % 2 == 0, route = EASY_ROUTE, "request completed");
            },
        };
        dispatcher::with_default(&self.dispatch, || {
            for sequence in 0..self.count {
                emit(sequence);
            }
        });
        core::mem::take(&mut *self.capture.0.lock())
    }
}

#[derive(Debug, Default)]
struct Wire {
    resource: ResourceAttributesWithSchema,
    batches: Arc<Mutex<Vec<Vec<u8>>>>,
}

impl SpanExporter for Wire {
    fn export(&self, batch: Vec<SpanData>) -> impl Future<Output = OTelSdkResult> + Send {
        let resource_spans = group_spans_by_resource_and_scope(batch, &self.resource);
        self.batches.lock().push(ExportTraceServiceRequest { resource_spans }.encode_to_vec());
        ready(Ok(()))
    }

    fn set_resource(&mut self, resource: &Resource) { self.resource = resource.into(); }
}

struct Traces {
    count: i64,
    regime: Regime,
}

impl Traces {
    fn new(count: u64, regime: Regime) -> Outcome<(Self, u64)> {
        let hard = regime == Regime::Hard;
        let count = i64::try_from(count)?;
        let expected = (0..count)
            .map(|sequence| ("delivery", sequence, if hard { HARD_ROUTE } else { EASY_ROUTE }, hard.then_some(("slow export", sequence + 4096)).into_iter().collect::<Vec<_>>()))
            .collect::<Vec<_>>();
        Ok((Self { count, regime }, fingerprint(&expected)))
    }

    fn emit(&self) -> Outcome<Vec<Vec<u8>>> {
        let wire = Wire::default();
        let batches = Arc::clone(&wire.batches);
        let resource = Resource::builder_empty().with_attribute(KeyValue::new("service.name", SERVICE)).build();
        let providers = Providers::new(&resource, Some(wire), None::<MetricExporter>, None::<LogExporter>);
        let dispatch = Dispatch::new(tracing_subscriber::registry().with(providers.layer()));
        let (batch, emit): (i64, fn(i64)) = match self.regime {
            Regime::Easy => (EASY_BATCH, |sequence| drop(tracing::info_span!(target: SCOPE, "delivery", sequence, route = EASY_ROUTE))),
            Regime::Hard => (HARD_BATCH, |sequence| {
                let span = tracing::info_span!(target: SCOPE, "delivery", sequence, route = HARD_ROUTE);
                span.in_scope(|| tracing::warn!(target: SCOPE, bytes = sequence + 4096, "slow export"));
            }),
        };
        let emitted = dispatcher::with_default(&dispatch, || {
            (0..self.count).step_by(usize::try_from(batch)?).try_for_each(|start| {
                (start..(start + batch).min(self.count)).for_each(emit);
                providers.tracer.force_flush()?;
                Ok::<_, Box<dyn core::error::Error>>(())
            })
        });
        let stopped = providers.tracer.shutdown();
        emitted?;
        stopped?;
        Ok(core::mem::take(&mut *batches.lock()))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn json_digest(output: &[u8]) -> Outcome<u64> {
    let records = output
        .strip_suffix(b"\n")
        .ok_or_else(|| invariant("structured JSON output lacks its final newline"))?
        .split(|byte| *byte == b'\n')
        .map(|line| {
            let mut decoder = serde_json::Deserializer::from_slice(line);
            let record = serde_path_to_error::deserialize(&mut decoder)?;
            decoder.end()?;
            Ok(record)
        })
        .collect::<Outcome<Vec<JsonRecord>>>()?;
    Ok(fingerprint(&records))
}

fn trace_digest(output: &[Vec<u8>]) -> Outcome<u64> {
    let mut rows = output
        .iter()
        .map(|batch| ExportTraceServiceRequest::decode(batch.as_slice()))
        .collect::<Result<Vec<_>, _>>()?
        .into_iter()
        .flat_map(|request| request.resource_spans)
        .map(|resource| {
            let service = resource.resource.as_ref().and_then(|resource| resource.attributes.iter().find(|entry| entry.key == "service.name")).and_then(|entry| entry.value.as_ref()?.value.as_ref());
            if !matches!(service, Some(ProtoValue::StringValue(name)) if name == SERVICE) {
                return Err(invariant("OTLP batch lost its resource").into());
            }
            Ok(resource.scope_spans)
        })
        .collect::<Outcome<Vec<_>>>()?
        .into_iter()
        .flatten()
        .map(|scope| {
            if scope.scope.as_ref().is_none_or(|scope| scope.name != "rasm-telemetry") {
                return Err(invariant("OTLP batch lost its instrumentation scope").into());
            }
            Ok(scope.spans)
        })
        .collect::<Outcome<Vec<_>>>()?
        .into_iter()
        .flatten()
        .map(|span| {
            let lookup = |key| span.attributes.iter().find(|entry| entry.key == key).and_then(|entry| entry.value.as_ref()?.value.as_ref());
            let Some(ProtoValue::IntValue(sequence)) = lookup("sequence") else {
                return Err(invariant("OTLP span lost sequence attribute").into());
            };
            let Some(ProtoValue::StringValue(route)) = lookup("route") else {
                return Err(invariant("OTLP span lost route attribute").into());
            };
            if span.span_id.len() != 8
                || span.span_id.iter().all(|byte| *byte == 0)
                || span.trace_id.len() != 16
                || span.trace_id.iter().all(|byte| *byte == 0)
                || span.start_time_unix_nano == 0
                || span.end_time_unix_nano < span.start_time_unix_nano
                || span.dropped_attributes_count != 0
                || span.dropped_events_count != 0
                || span.dropped_links_count != 0
            {
                return Err(invariant("OTLP span lacks ID or time, or lost recorded data").into());
            }
            let events = span
                .events
                .iter()
                .map(|event| {
                    let bytes = event.attributes.iter().find(|entry| entry.key == "bytes").and_then(|entry| entry.value.as_ref()?.value.as_ref());
                    let Some(ProtoValue::IntValue(bytes)) = bytes else {
                        return Err(invariant("OTLP span event lost its byte count").into());
                    };
                    Ok((event.name.clone(), *bytes))
                })
                .collect::<Outcome<Vec<_>>>()?;
            Ok((span.name.clone(), *sequence, route.clone(), events))
        })
        .collect::<Outcome<Vec<_>>>()?;
    rows.sort_unstable_by_key(|row| row.1);
    Ok(fingerprint(&rows))
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub(super) fn cases() -> Vec<Case> {
    let disabled = [("easy-10000", 10_000), ("hard-1000000", 1_000_000)].into_iter().map(|(scale, count)| {
        Case::new(
            Id { suite: Suite::Telemetry, name: "disabled-span-event", scale, throughput: Throughput::Elements(count * 2), allocation: AllocationGate::Zero },
            move || Ok(Disabled::new(count)),
            |fixture| Ok(fixture.emit()),
            |output| Ok(fingerprint(output)),
        )
    });
    let logs = [("easy-128", 128, Regime::Easy), ("easy-2048", 2048, Regime::Easy), ("hard-128", 128, Regime::Hard), ("hard-2048", 2048, Regime::Hard)].into_iter().map(|(scale, count, regime)| {
        Case::new(
            Id { suite: Suite::Telemetry, name: "structured-json", scale, throughput: Throughput::Elements(count), allocation: AllocationGate::Balanced },
            move || Ok(Logs::new(count, regime)),
            |fixture| Ok(fixture.emit()),
            |output| json_digest(output),
        )
    });
    let traces =
        [("easy-512", 512, Regime::Easy), ("easy-10000", 10_000, Regime::Easy), ("hard-512", 512, Regime::Hard), ("hard-10000", 10_000, Regime::Hard)].into_iter().map(|(scale, count, regime)| {
            Case::new(
                Id { suite: Suite::Telemetry, name: "batched-otlp-protobuf", scale, throughput: Throughput::Elements(count), allocation: AllocationGate::Balanced },
                move || Traces::new(count, regime),
                Traces::emit,
                |output| trace_digest(output),
            )
        });
    disabled.chain(logs).chain(traces).collect()
}
