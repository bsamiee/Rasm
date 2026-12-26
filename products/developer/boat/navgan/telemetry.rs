use core::time::Duration;
use std::time::SystemTime;

use enum_map::EnumMap;
use opentelemetry::metrics::{Meter, MeterProvider as _};
use opentelemetry::{InstrumentationScope, KeyValue};
use opentelemetry_sdk::Resource;
use opentelemetry_sdk::metrics::Temporality;
use opentelemetry_semantic_conventions::attribute::{ERROR_TYPE, SERVICE_NAME, SERVICE_VERSION};
use rasm_telemetry::export::{self, Providers, Signal};

use crate::SERVICE;
use crate::output::Seconds;
use crate::runs::{Local, Phases, Record, Removed, Supplied};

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

    const fn run(record: &Record) -> Self {
        match (&record.error, &record.end) {
            (Some(_), _) => Self::EngineFailed,
            (_, Some(end)) if end.outcome.failed_step.is_some() => Self::StepFailed,
            (_, Some(end)) if end.outcome.cancelled => Self::Cancelled,
            _ => Self::exit(record.exit_code),
        }
    }

    fn error(self) -> Option<&'static str> { (self != Self::Success).then_some(self.into_str()) }
}

#[derive(Clone, Copy)]
struct RunMetrics<'run> {
    start: &'static str,
    outcome: Outcome,
    project: Option<&'run str>,
    acquired: Option<&'static str>,
    slow: Option<bool>,
}

impl RunMetrics<'_> {
    fn record(self, meter: &Meter, duration: Option<f64>) {
        let start = || KeyValue::new("start", self.start);
        let slow = || self.slow.map(|value| KeyValue::new("slow_machine", value));
        let labels = [
            Some(start()),
            Some(KeyValue::new("outcome", self.outcome.into_str())),
            self.project.map(|value| KeyValue::new("project", value.to_owned())),
            self.acquired.map(|value| KeyValue::new("acquired", value)),
            slow(),
        ];
        meter.u64_counter("boatparty.runs").with_unit("{run}").build().add(1, &labels.into_iter().flatten().collect::<Vec<_>>());
        duration.into_iter().for_each(|seconds| {
            let labels = [Some(start()), slow()].into_iter().flatten().collect::<Vec<_>>();
            meter.f64_histogram("boatparty.run.duration").with_unit("s").build().record(seconds, &labels);
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn emit_run(record: &Record, started: SystemTime) {
    with_exporter(|providers, meter| {
        let sandbox = record.sandbox.as_ref();
        let cold = sandbox.filter(|sandbox| sandbox.start.member);
        let (seconds, outcome) = (record.seconds.value(), Outcome::run(record));
        let start = cold.map_or("running", |_| "waited");
        let slow = sandbox.and_then(|sandbox| sandbox.slow_machine);
        let project = record.call.project.as_deref();
        let acquired = sandbox.map(|sandbox| sandbox.acquired);
        let error = outcome.error().map(|code| record.error.unwrap_or(code));
        report(providers, "boatparty.run", started, seconds, error, || {
            let end = record.end.as_ref().map(|end| &end.outcome);
            let optional = [
                attribute!("project", project.map(str::to_owned)),
                attribute!("member", sandbox.map(|sandbox| sandbox.member.clone())),
                attribute!("sandbox", sandbox.map(|sandbox| sandbox.sandbox.clone())),
                attribute!("acquired", acquired),
                attribute!("slow_machine", slow),
                attribute!("warm", sandbox.map(|sandbox| sandbox.warm)),
                attribute!("exit_code", record.exit_code.map(i64::from)),
                attribute!("repeats", record.repeats.and_then(|count| i64::try_from(count).ok())),
                attribute!("thread_mib_per_second", sandbox.and_then(|sandbox| sandbox.thread_mib_per_second).map(i64::from)),
                attribute!("cpu_steal_percent", end.and_then(|outcome| outcome.cpu_steal_percent).map(i64::from)),
                attribute!("prep_seconds", end.and_then(|outcome| outcome.prep_seconds).map(Seconds::value)),
                attribute!("start_seconds", cold.map(|sandbox| sandbox.start.start_seconds.value())),
                attribute!("prepare_seconds", cold.map(|sandbox| sandbox.start.prepare_seconds.value())),
                error.map(|value| KeyValue::new(ERROR_TYPE, value)),
            ];
            let Phases { waited, connect, snapshot, transfer, apply, steps, launch, .. } = record.phases;
            [
                KeyValue::new("boatparty.start", start),
                KeyValue::new("boatparty.outcome", outcome.into_str()),
                KeyValue::new("boatparty.waited_seconds", waited.value()),
                KeyValue::new("boatparty.connect_seconds", connect.value()),
                KeyValue::new("boatparty.snapshot_seconds", snapshot.value()),
                KeyValue::new("boatparty.transfer_seconds", transfer.value()),
                KeyValue::new("boatparty.apply_seconds", apply.value()),
                KeyValue::new("boatparty.steps_seconds", steps.value()),
                KeyValue::new("boatparty.launch_seconds", launch.value()),
            ]
            .into_iter()
            .chain(optional.into_iter().flatten())
            .collect()
        });
        meter.into_iter().for_each(|meter| RunMetrics { project, start, outcome, acquired, slow }.record(meter, Some(seconds)));
    });
}

pub(crate) fn emit_supply(supplied: &Supplied<'_>, started: SystemTime) {
    with_exporter(|providers, meter| {
        let start = supplied.start.member.then_some("created").unwrap_or("none");
        let error = supplied.error.as_deref();
        let outcome = error.map_or(Outcome::Success, |_| Outcome::EngineFailed);
        let seconds = supplied.seconds.value();
        report(providers, "boatparty.supply", started, seconds, error, || {
            [
                KeyValue::new("boatparty.project", supplied.project.to_owned()),
                KeyValue::new("boatparty.member", supplied.member.to_owned()),
                KeyValue::new("boatparty.start", start),
                KeyValue::new("boatparty.outcome", outcome.into_str()),
                KeyValue::new("boatparty.start_seconds", supplied.start.start_seconds.value()),
                KeyValue::new("boatparty.open_seconds", supplied.start.open_seconds.value()),
                KeyValue::new("boatparty.prepare_seconds", supplied.start.prepare_seconds.value()),
            ]
            .into_iter()
            .chain(
                [
                    attribute!("sandbox", supplied.sandbox.map(str::to_owned)),
                    attribute!("thread_mib_per_second", supplied.thread_mib_per_second.map(i64::from)),
                    error.map(|value| KeyValue::new(ERROR_TYPE, value.to_owned())),
                ]
                .into_iter()
                .flatten(),
            )
            .collect()
        });
        meter.into_iter().for_each(|meter| {
            RunMetrics { project: Some(supplied.project), start, outcome, acquired: None, slow: None }.record(meter, supplied.start.member.then_some(seconds));
            [("boatparty.starts.used", supplied.starts_day_used), ("boatparty.starts.limit", supplied.starts_day_limit)]
                .into_iter()
                .filter_map(|(name, value)| Some((name, value?)))
                .for_each(|(name, value)| meter.u64_gauge(name).with_unit("{start}").build().record(value, &[]));
        });
    });
}

pub(crate) fn emit_local(local: &Local, started: SystemTime) {
    with_exporter(|providers, meter| {
        let (start, outcome, project) = ("local", Outcome::exit(local.exit_code.map(i32::from)), local.call.project.as_deref());
        report(providers, "boatparty.local", started, local.seconds.value(), outcome.error(), || {
            [
                Some(KeyValue::new("boatparty.start", start)),
                Some(KeyValue::new("boatparty.outcome", outcome.into_str())),
                attribute!("project", project.map(str::to_owned)),
                attribute!("exit_code", local.exit_code.map(i64::from)),
            ]
            .into_iter()
            .flatten()
            .collect()
        });
        meter.into_iter().for_each(|meter| RunMetrics { project, start, outcome, acquired: None, slow: None }.record(meter, None));
    });
}

pub(crate) fn emit_shards(project: Option<&str>, shards: usize, command_seconds: Option<f64>, exit_code: u8, seconds: f64, started: SystemTime) {
    with_exporter(|providers, meter| {
        let (start, outcome) = ("split", Outcome::exit(Some(i32::from(exit_code))));
        report(providers, "boatparty.shards", started, seconds, outcome.error(), || {
            [
                Some(KeyValue::new("boatparty.start", start)),
                Some(KeyValue::new("boatparty.outcome", outcome.into_str())),
                Some(KeyValue::new("boatparty.shards", i64::try_from(shards).unwrap_or(i64::MAX))),
                Some(KeyValue::new("boatparty.exit_code", i64::from(exit_code))),
                attribute!("project", project.map(str::to_owned)),
                attribute!("command_seconds", command_seconds),
            ]
            .into_iter()
            .flatten()
            .collect()
        });
        meter.into_iter().for_each(|meter| RunMetrics { project, start, outcome, acquired: None, slow: None }.record(meter, Some(seconds)));
    });
}

pub(crate) fn emit_removal(removed: &Removed<'_>) {
    with_exporter(|_, meter| {
        meter.into_iter().for_each(|meter| {
            let served = (removed.commands > 0).then_some("commands").unwrap_or("none");
            meter.u64_counter("boatparty.removals").with_unit("{sandbox}").build().add(1, &[
                KeyValue::new("project", removed.project.to_owned()),
                KeyValue::new("reason", removed.reason.into_str()),
                KeyValue::new("served", served),
            ]);
        });
    });
}

fn report(providers: &Providers, name: &'static str, started: SystemTime, seconds: f64, error: Option<&str>, attributes: impl FnOnce() -> Vec<KeyValue>) {
    let elapsed = Duration::try_from_secs_f64(seconds.max(0.0)).ok();
    elapsed.into_iter().for_each(|elapsed| providers.record_span(InstrumentationScope::builder(SERVICE).build(), name, started, elapsed, error, attributes));
}

// --- [COMPOSITION] ---------------------------------------------------------------------

fn with_exporter(emit: impl FnOnce(&Providers, Option<&Meter>)) {
    let exported = Signal::configured(&[Signal::Traces, Signal::Metrics]);
    exported.values().any(|&signal| signal).then(|| {
        let service = [KeyValue::new(SERVICE_NAME, SERVICE), KeyValue::new(SERVICE_VERSION, env!("CARGO_PKG_VERSION"))];
        let traces = exported[Signal::Traces].then(|| export::resource(exported, service.clone()).build());
        let metrics = exported[Signal::Metrics].then(|| Resource::builder_empty().with_attributes(service).build());
        let (providers, _) = Providers::otlp_http(EnumMap::from_array([traces.as_ref(), metrics.as_ref(), None]), TIMEOUT, Some(Temporality::Delta));
        let meter = providers.meter.as_ref().map(|provider| provider.meter_with_scope(InstrumentationScope::builder(SERVICE).build()));
        emit(&providers, meter.as_ref());
        drop(providers.shutdown(TIMEOUT));
    });
}
