use core::iter;
use core::time::Duration;
use std::error::Report;
use std::time::SystemTime;

use enum_map::EnumMap;
use jiff::Timestamp;
use opentelemetry::metrics::{Meter, MeterProvider as _};
use opentelemetry::{InstrumentationScope, KeyValue};
use opentelemetry_sdk::Resource;
use opentelemetry_sdk::metrics::Temporality;
use opentelemetry_semantic_conventions::attribute::{ERROR_TYPE, PROCESS_WORKING_DIRECTORY, SERVICE_NAME, SERVICE_VERSION};
use rasm_telemetry::export::{self, Providers, Signal};

use crate::SERVICE;
use crate::output::Seconds;
use crate::runs::{Call, Local, Record, Removed, Started, Supplied};
use crate::state::LeaseKind;

// --- [VALUES] --------------------------------------------------------------------------

const TIMEOUT: Duration = Duration::from_millis(500);

macro_rules! attribute {
    ($name:literal, $value:expr) => {
        $value.map(|value| KeyValue::new(concat!("boatparty.", $name), value))
    };
}

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy, Debug, PartialEq, Eq, strum::IntoStaticStr)]
#[strum(serialize_all = "lowercase", const_into_str)]
enum Outcome {
    Success,
    Failure,
    Cancelled,
    #[strum(serialize = "engine failed")]
    EngineFailed,
    #[strum(serialize = "step failed")]
    StepFailed,
}

impl Outcome {
    const fn exit(code: Option<i32>) -> Self {
        match code {
            Some(0) => Self::Success,
            Some(_) => Self::Failure,
            None => Self::Cancelled,
        }
    }

    fn error(self) -> Option<&'static str> { (self != Self::Success).then_some(self.into_str()) }
}

struct Event<'run> {
    name: &'static str,
    start: &'static str,
    outcome: Outcome,
    project: Option<&'run str>,
    directory: Option<&'run str> = None,
    error: Option<&'run str> = None,
}

impl Event<'_> {
    fn emit<const N: usize>(&self, providers: &Providers, started: Timestamp, elapsed: Duration, attributes: impl FnOnce() -> [Option<KeyValue>; N]) {
        match SystemTime::try_from(started) {
            Err(error) => tracing::debug!(error = %Report::new(&error), "span start is outside the system clock range"),
            Ok(at) => providers.record_span(scope(), self.name, at, elapsed, self.error.or_else(|| self.outcome.error()), || {
                iter::chain(
                    [
                        Some(KeyValue::new("boatparty.start", self.start)),
                        Some(KeyValue::new("boatparty.outcome", self.outcome.into_str())),
                        attribute!("project", self.project.map(str::to_owned)),
                        self.directory.map(|path| KeyValue::new(PROCESS_WORKING_DIRECTORY, path.to_owned())),
                        self.error.map(|value| KeyValue::new(ERROR_TYPE, value.to_owned())),
                    ],
                    attributes(),
                )
                .flatten()
            }),
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn emit_run(record: &Record, started: Timestamp, launched: Option<LeaseKind>, elapsed: Duration) {
    let signals: &[Signal] = match launched {
        Some(LeaseKind::Run) => &[Signal::Traces, Signal::Metrics],
        Some(LeaseKind::Serve | LeaseKind::Session) | None => &[Signal::Traces],
    };
    with_exporter(signals, |providers, meter| {
        let allocation = record.sandbox.as_ref();
        let cold = allocation.filter(|sandbox| sandbox.start.member);
        let outcome = match (&record.error, &record.end) {
            (Some(_), _) => Outcome::EngineFailed,
            (_, Some(end)) if end.outcome.failed_step.is_some() => Outcome::StepFailed,
            (_, Some(end)) if end.outcome.cancelled => Outcome::Cancelled,
            _ => Outcome::exit(record.exit_code),
        };
        let event = Event {
            name: "boatparty.run",
            start: cold.map_or("running", |_| "waited"),
            outcome,
            project: record.call.project.as_deref(),
            directory: record.call.workspace.as_deref(),
            error: outcome.error().map(|code| record.error.unwrap_or(code)),
        };
        let slow = allocation.and_then(|sandbox| sandbox.slow_machine);
        let acquired = allocation.map(|sandbox| sandbox.acquired);
        event.emit(providers, started, elapsed, || {
            let end = record.end.as_ref().map(|end| &end.outcome);
            let phases = record.phases;
            [
                attribute!("slow_machine", slow),
                attribute!("acquired", acquired),
                attribute!("member", allocation.map(|sandbox| sandbox.member.clone())),
                attribute!("sandbox", allocation.map(|sandbox| sandbox.sandbox.clone())),
                attribute!("warm", allocation.map(|sandbox| sandbox.warm)),
                attribute!("exit_code", record.exit_code.map(i64::from)),
                attribute!("repeats", record.repeats.and_then(|count| i64::try_from(count).ok())),
                attribute!("thread_mib_per_second", allocation.and_then(|sandbox| sandbox.thread_mib_per_second).map(i64::from)),
                attribute!("cpu_steal_percent", end.and_then(|result| result.cpu_steal_percent).map(i64::from)),
                attribute!(
                    "cgroup_cpu_seconds",
                    end.filter(|_| launched == Some(LeaseKind::Run)).and_then(|result| result.resources.cpu_usage_usec).map(|usage| Duration::from_micros(usage).as_secs_f64())
                ),
                attribute!("prep_seconds", end.and_then(|result| result.prep_seconds).map(Seconds::value)),
                attribute!("start_seconds", cold.map(|sandbox| sandbox.start.start_seconds.value())),
                attribute!("prepare_seconds", cold.map(|sandbox| sandbox.start.prepare_seconds.value())),
                Some(KeyValue::new("boatparty.waited_seconds", phases.waited.value())),
                Some(KeyValue::new("boatparty.connect_seconds", phases.connect.value())),
                Some(KeyValue::new("boatparty.snapshot_seconds", phases.snapshot.value())),
                Some(KeyValue::new("boatparty.transfer_seconds", phases.transfer.value())),
                Some(KeyValue::new("boatparty.apply_seconds", phases.apply.value())),
                Some(KeyValue::new("boatparty.steps_seconds", phases.steps.value())),
                Some(KeyValue::new("boatparty.launch_seconds", phases.launch.value())),
            ]
        });
        meter.into_iter().for_each(|meter| {
            let duration = [Some(KeyValue::new("start", event.start)), slow.map(|value| KeyValue::new("slow_machine", value))];
            let dimensions =
                [Some(KeyValue::new("outcome", outcome.into_str())), event.project.map(|value| KeyValue::new("project", value.to_owned())), acquired.map(|value| KeyValue::new("acquired", value))];
            let mut labels = Vec::with_capacity(duration.len() + dimensions.len());
            labels.extend(duration.into_iter().flatten());
            meter.f64_histogram("boatparty.run.duration").with_unit("s").build().record(elapsed.as_secs_f64(), &labels);
            labels.extend(dimensions.into_iter().flatten());
            meter.u64_counter("boatparty.runs").with_unit("{run}").build().add(1, &labels);
        });
    });
}

pub(crate) fn emit_supply(supplied: &Supplied<'_>, started: Timestamp, elapsed: Duration) {
    with_exporter(&[Signal::Traces, Signal::Metrics], |providers, meter| {
        let error = supplied.error.as_deref();
        Event {
            name: "boatparty.supply",
            start: match supplied.start {
                Started { member: true, .. } => "created",
                Started { member: false, .. } => "none",
            },
            outcome: error.map_or(Outcome::Success, |_| Outcome::EngineFailed),
            project: Some(supplied.project),
            error,
            ..
        }
        .emit(providers, started, elapsed, || {
            [
                Some(KeyValue::new("boatparty.member", supplied.member.to_owned())),
                Some(KeyValue::new("boatparty.start_seconds", supplied.start.start_seconds.value())),
                Some(KeyValue::new("boatparty.open_seconds", supplied.start.open_seconds.value())),
                Some(KeyValue::new("boatparty.prepare_seconds", supplied.start.prepare_seconds.value())),
                attribute!("sandbox", supplied.sandbox.map(str::to_owned)),
                attribute!("thread_mib_per_second", supplied.thread_mib_per_second.map(i64::from)),
            ]
        });
        meter.into_iter().for_each(|meter| {
            [("boatparty.starts.used", supplied.starts_day_used), ("boatparty.starts.limit", supplied.starts_day_limit)]
                .into_iter()
                .filter_map(|(name, value)| Some((name, value?)))
                .for_each(|(name, value)| meter.u64_gauge(name).with_unit("{start}").build().record(value, &[]));
        });
    });
}

pub(crate) fn emit_local(local: &Local, started: Timestamp, elapsed: Duration) {
    with_exporter(&[Signal::Traces], |providers, _| {
        Event {
            name: "boatparty.local",
            start: "local",
            outcome: Outcome::exit(local.exit_code.map(i32::from)),
            project: local.call.project.as_deref(),
            directory: local.call.workspace.as_deref(),
            ..
        }
        .emit(providers, started, elapsed, || [attribute!("exit_code", local.exit_code.map(i64::from))]);
    });
}

pub(crate) fn emit_shards(call: &Call, shards: usize, command_seconds: Option<f64>, exit_code: u8, elapsed: Duration, started: Timestamp) {
    with_exporter(&[Signal::Traces], |providers, _| {
        Event { name: "boatparty.shards", start: "split", outcome: Outcome::exit(Some(i32::from(exit_code))), project: call.project.as_deref(), directory: call.workspace.as_deref(), .. }.emit(
            providers,
            started,
            elapsed,
            || {
                [
                    Some(KeyValue::new("boatparty.shards", i64::try_from(shards).unwrap_or(i64::MAX))),
                    Some(KeyValue::new("boatparty.exit_code", i64::from(exit_code))),
                    attribute!("command_seconds", command_seconds),
                ]
            },
        );
    });
}

pub(crate) fn emit_removal(removed: &Removed<'_>) {
    with_exporter(&[Signal::Metrics], |_, meter| {
        meter.into_iter().for_each(|meter| {
            let served = match removed.commands {
                0 => "none",
                _ => "commands",
            };
            meter.u64_counter("boatparty.removals").with_unit("{sandbox}").build().add(1, &[
                KeyValue::new("project", removed.project.to_owned()),
                KeyValue::new("reason", removed.reason.into_str()),
                KeyValue::new("served", served),
            ]);
        });
    });
}

fn scope() -> InstrumentationScope { InstrumentationScope::builder(SERVICE).build() }

// --- [COMPOSITION] ---------------------------------------------------------------------

fn with_exporter(signals: &[Signal], emit: impl FnOnce(&Providers, Option<&Meter>)) {
    let exported = Signal::configured(signals);
    exported.values().any(|&signal| signal).then(|| {
        let service = [KeyValue::new(SERVICE_NAME, SERVICE), KeyValue::new(SERVICE_VERSION, env!("CARGO_PKG_VERSION"))];
        let traces = exported[Signal::Traces].then(|| export::resource(exported, service.clone()).build());
        let metrics = exported[Signal::Metrics].then(|| Resource::builder_empty().with_attributes(service).build());
        let (providers, _) = Providers::otlp_http(EnumMap::from_array([traces.as_ref(), metrics.as_ref(), None]), TIMEOUT, Some(Temporality::Delta));
        let meter = providers.meter.as_ref().map(|provider| provider.meter_with_scope(scope()));
        emit(&providers, meter.as_ref());
        drop(providers.shutdown(TIMEOUT));
    });
}
