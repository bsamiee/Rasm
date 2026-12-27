use core::iter;
use core::time::Duration;
use std::error::Report;
use std::time::SystemTime;

use enum_map::EnumMap;
use opentelemetry::metrics::{Meter, MeterProvider as _};
use opentelemetry::{InstrumentationScope, KeyValue};
use opentelemetry_sdk::Resource;
use opentelemetry_sdk::metrics::Temporality;
use opentelemetry_semantic_conventions::attribute::{ERROR_TYPE, PROCESS_WORKING_DIRECTORY, SERVICE_NAME, SERVICE_VERSION};
use rasm_telemetry::export::{self, Providers, Signal};

use crate::SERVICE;
use crate::output::Seconds;
use crate::runs::{Completion, Execution, Record, RecordKind, Removed, Started, Supplied, Timing};

// --- [VALUES] --------------------------------------------------------------------------

const TIMEOUT: Duration = Duration::from_millis(500);

macro_rules! namespaced {
    ($name:literal) => {
        concat!(env!("CARGO_PKG_NAME"), ".", $name)
    };
}

macro_rules! attribute {
    ($name:literal, $value:expr) => {
        $value.map(|value| KeyValue::new(namespaced!($name), value))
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
    fn emit<const N: usize>(&self, providers: &Providers, timing: Timing, attributes: impl FnOnce() -> [Option<KeyValue>; N]) {
        match SystemTime::try_from(timing.started) {
            Err(error) => tracing::debug!(error = %Report::new(&error), "span start is outside the system clock range"),
            Ok(at) => providers.record_span(scope(), self.name, at, timing.elapsed, self.error.or_else(|| self.outcome.error()), || {
                iter::chain(
                    [
                        Some(KeyValue::new(namespaced!("start"), self.start)),
                        Some(KeyValue::new(namespaced!("outcome"), self.outcome.into_str())),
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

pub(crate) fn emit_run(record: &Record, launched: bool) {
    let Execution { call, phases, .. } = &record.execution;
    let ran = call.kind == RecordKind::Run && launched;
    with_exporter(&[Signal::Traces, Signal::Metrics][..=usize::from(ran)], |providers, meter| {
        let allocation = record.execution.sandbox.as_ref();
        let cold = allocation.filter(|sandbox| sandbox.start.member);
        let outcome = match (&record.error, &record.end) {
            (Some(_), _) => Outcome::EngineFailed,
            (_, Some(end)) if end.outcome.failed_step.is_some() => Outcome::StepFailed,
            (_, Some(end)) if end.outcome.cancelled => Outcome::Cancelled,
            _ => Outcome::exit(record.exit_code),
        };
        let event = Event {
            name: namespaced!("run"),
            start: cold.map_or("running", |_| "waited"),
            outcome,
            project: call.project.as_deref(),
            directory: call.workspace.as_deref(),
            error: outcome.error().map(|code| record.error.unwrap_or(code)),
        };
        let slow = allocation.and_then(|sandbox| sandbox.slow_machine);
        let acquired = allocation.map(|sandbox| sandbox.acquired);
        event.emit(providers, record.timing, || {
            let end = record.end.as_ref().map(|end| &end.outcome);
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
                attribute!("cgroup_cpu_seconds", end.filter(|_| ran).and_then(|result| result.resources.cpu_usage_usec).map(|usage| Duration::from_micros(usage).as_secs_f64())),
                attribute!("prep_seconds", end.and_then(|result| result.prep_seconds).map(Seconds::value)),
                attribute!("start_seconds", cold.map(|sandbox| sandbox.start.start_seconds.value())),
                attribute!("prepare_seconds", cold.map(|sandbox| sandbox.start.prepare_seconds.value())),
                Some(KeyValue::new(namespaced!("waited_seconds"), phases.waited.value())),
                Some(KeyValue::new(namespaced!("connect_seconds"), phases.connect.value())),
                Some(KeyValue::new(namespaced!("snapshot_seconds"), phases.snapshot.value())),
                Some(KeyValue::new(namespaced!("transfer_seconds"), phases.transfer.value())),
                Some(KeyValue::new(namespaced!("apply_seconds"), phases.apply.value())),
                Some(KeyValue::new(namespaced!("steps_seconds"), phases.steps.value())),
                Some(KeyValue::new(namespaced!("launch_seconds"), phases.launch.value())),
            ]
        });
        meter.into_iter().for_each(|meter| {
            let duration = [Some(KeyValue::new("start", event.start)), slow.map(|value| KeyValue::new("slow_machine", value))];
            let dimensions =
                [Some(KeyValue::new("outcome", outcome.into_str())), event.project.map(|value| KeyValue::new("project", value.to_owned())), acquired.map(|value| KeyValue::new("acquired", value))];
            let mut labels = Vec::with_capacity(duration.len() + dimensions.len());
            labels.extend(duration.into_iter().flatten());
            meter.f64_histogram(namespaced!("run.duration")).with_unit("s").build().record(record.timing.elapsed.as_secs_f64(), &labels);
            labels.extend(dimensions.into_iter().flatten());
            meter.u64_counter(namespaced!("runs")).with_unit("{run}").build().add(1, &labels);
        });
    });
}

pub(crate) fn emit_supply(supplied: &Supplied<'_>) {
    with_exporter(&[Signal::Traces, Signal::Metrics], |providers, meter| {
        let error = supplied.error.as_deref();
        Event {
            name: namespaced!("supply"),
            start: match supplied.start {
                Started { member: true, .. } => "created",
                Started { member: false, .. } => "none",
            },
            outcome: error.map_or(Outcome::Success, |_| Outcome::EngineFailed),
            project: Some(supplied.project),
            error,
            ..
        }
        .emit(providers, supplied.timing, || {
            [
                Some(KeyValue::new(namespaced!("member"), supplied.member.to_owned())),
                Some(KeyValue::new(namespaced!("start_seconds"), supplied.start.start_seconds.value())),
                Some(KeyValue::new(namespaced!("open_seconds"), supplied.start.open_seconds.value())),
                Some(KeyValue::new(namespaced!("prepare_seconds"), supplied.start.prepare_seconds.value())),
                attribute!("sandbox", supplied.sandbox.map(str::to_owned)),
                attribute!("thread_mib_per_second", supplied.thread_mib_per_second.map(i64::from)),
            ]
        });
        meter.into_iter().for_each(|meter| {
            [(namespaced!("starts.used"), supplied.starts_day_used), (namespaced!("starts.limit"), supplied.starts_day_limit)]
                .into_iter()
                .filter_map(|(name, value)| Some((name, value?)))
                .for_each(|(name, value)| meter.u64_gauge(name).with_unit("{start}").build().record(value, &[]));
        });
    });
}

pub(crate) fn emit_completion(completed: &Completion<'_>) {
    with_exporter(&[Signal::Traces], |providers, _| {
        let Completion { timing, call, exit_code, shards } = completed;
        let (name, start) = shards.as_ref().map_or((namespaced!("local"), "local"), |_| (namespaced!("shards"), "split"));
        Event { name, start, outcome: Outcome::exit(Some(i32::from(*exit_code))), project: call.project.as_deref(), directory: call.workspace.as_deref(), .. }.emit(providers, *timing, || {
            [
                attribute!("shards", shards.as_ref().map(|shard| shard.shards.saturating_cast::<i64>())),
                Some(KeyValue::new(namespaced!("exit_code"), i64::from(*exit_code))),
                attribute!("command_seconds", shards.as_ref().and_then(|shard| shard.command_seconds).map(Seconds::value)),
            ]
        });
    });
}

pub(crate) fn emit_removal(removed: &Removed<'_>) {
    with_exporter(&[Signal::Metrics], |_, meter| {
        meter.into_iter().for_each(|meter| {
            let served = match removed.commands {
                0 => "none",
                _ => "commands",
            };
            meter.u64_counter(namespaced!("removals")).with_unit("{sandbox}").build().add(1, &[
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
