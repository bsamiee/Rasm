use core::error::Error;
use core::mem::DropGuard;
use core::num::NonZero;
use core::str::FromStr as _;
use core::time::Duration;
use core::{any, iter, mem};
use std::error::Report;
use std::ffi::OsStr;
use std::io::Write as _;
use std::sync::Arc;
use std::sync::mpsc::{self, SyncSender};
use std::sync::nonpoison::Mutex;
use std::thread::{self, JoinHandle};
use std::{env, io, panic, process};

use anstream::{AutoStream, ColorChoice};
use bytesize::ByteSize;
use camino::Utf8PathBuf;
use clap::parser::ValueSource;
use clap::{Arg, Args, Command, ValueEnum, value_parser};
use clap_builder::builder::{PossibleValue, TypedValueParser};
use clap_builder::error::ContextKind;
use either::Either;
use enum_map::EnumMap;
use itertools::Itertools as _;
use jiff::{Span, SpanRelativeTo};
use nonempty_collections::NEVec;
use opentelemetry::context::FutureExt as _;
use opentelemetry::propagation::{Extractor, TextMapCompositePropagator, TextMapPropagator};
use opentelemetry::{Context, KeyValue, global};
use opentelemetry_otlp::{OTEL_EXPORTER_OTLP_ENDPOINT, OTEL_EXPORTER_OTLP_LOGS_ENDPOINT, OTEL_EXPORTER_OTLP_METRICS_ENDPOINT, OTEL_EXPORTER_OTLP_TRACES_ENDPOINT};
use opentelemetry_sdk::propagation::{BaggagePropagator, TraceContextPropagator};
use opentelemetry_semantic_conventions::attribute::{EXCEPTION_MESSAGE, EXCEPTION_STACKTRACE, EXCEPTION_TYPE, SERVICE_NAME, SERVICE_VERSION};
use tokio::task;
use tracing::{Dispatch, Level, Subscriber, dispatcher, field, subscriber};
use tracing_log::LogTracer;
use tracing_subscriber::filter::{Directive, LevelFilter, filter_fn};
use tracing_subscriber::layer::{self, Layered, SubscriberExt as _};
use tracing_subscriber::registry::LookupSpan;
use tracing_subscriber::{EnvFilter, Registry, fmt, reload};

use crate::ObservabilityError;
use crate::events::{PANIC, record_panics};
use crate::export::{self, Providers, Signal};
use crate::logs::Json;
use crate::metrics::{self, ProcessDetail};
use crate::rotation::{Age, RotatingFile, Rotation};

// --- [TYPES] ---------------------------------------------------------------------------

// --- [ALIASES]

pub trait Layer = layer::Layer<Layered<reload::Layer<EnvFilter, Registry>, Registry>> + Send + Sync + 'static;

pub trait MakeWriter = for<'writer> fmt::MakeWriter<'writer> + Clone + Send + Sync + 'static;

// --- [ARGUMENT_PARSING]

#[derive(Clone, Copy, Debug)]
pub enum Variable {
    Prefixed,
    Standard,
}

impl clap::builder::ArgExt for Variable {}

#[derive(Clone, Debug)]
pub struct Refusal {
    setting: Option<Box<str>>,
    error: Arc<clap::Error>,
}

#[derive(Clone, Debug)]
pub struct Lenient<P>(pub P);

impl<P> TypedValueParser for Lenient<P>
where P: TypedValueParser
{
    type Value = Result<Option<P::Value>, Refusal>;

    fn parse_ref(&self, cmd: &Command, arg: Option<&Arg>, value: &OsStr) -> Result<Self::Value, clap::Error> { self.parse_ref_(cmd, arg, value, ValueSource::CommandLine) }

    fn parse_ref_(&self, cmd: &Command, arg: Option<&Arg>, value: &OsStr, source: ValueSource) -> Result<Self::Value, clap::Error> {
        Ok((!value.is_empty()).then(|| self.0.parse_ref_(cmd, arg, value, source)).transpose().map_err(|error| Refusal {
            setting: arg.map(|arg| match source {
                ValueSource::EnvVariable if let Some(variable) = arg.get_env().and_then(OsStr::to_str) => variable.into(),
                _ => arg.to_string().into(),
            }),
            error: Arc::new(error),
        }))
    }

    fn possible_values(&self) -> Option<Box<dyn Iterator<Item = PossibleValue> + '_>> { self.0.possible_values() }
}

// --- [PROPAGATION]

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, ValueEnum)]
#[value(rename_all = "lowercase")]
enum Propagator {
    TraceContext,
    Baggage,
    None,
}

#[derive(Args, Debug)]
#[group(skip)]
struct Parent {
    #[arg(long, global = true, hide = true, env, add = Variable::Standard)]
    traceparent: Option<String>,
    #[arg(long, global = true, hide = true, env, add = Variable::Standard)]
    tracestate: Option<String>,
    #[arg(long, global = true, hide = true, env, add = Variable::Standard)]
    baggage: Option<String>,
}

impl Parent {
    fn fields(&self) -> impl Iterator<Item = (&'static str, &str)> {
        let Self { traceparent, tracestate, baggage } = self;
        [(stringify!(traceparent), traceparent), (stringify!(tracestate), tracestate), (stringify!(baggage), baggage)].into_iter().filter_map(|(key, value)| Some((key, value.as_deref()?)))
    }
}

impl Extractor for Parent {
    fn get(&self, key: &str) -> Option<&str> { self.fields().find_map(|(name, value)| name.eq_ignore_ascii_case(key).then_some(value)) }

    fn keys(&self) -> Vec<&str> { self.fields().map(|(key, _)| key).collect() }
}

// --- [SETTINGS]

#[derive(Clone, Copy, Debug, PartialEq, Eq, ValueEnum)]
#[value(rename_all = "lowercase")]
enum Exporter {
    None,
    Otlp,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, ValueEnum)]
enum Target {
    File,
    Stderr,
}

#[derive(Debug)]
pub struct Program {
    pub scopes: Vec<(&'static str, Option<LevelFilter>)>,
    pub level: LevelFilter = LevelFilter::INFO,
    pub attributes: Vec<KeyValue> = Vec::new(),
    pub refused: Vec<Refusal> = Vec::new(),
    pub process_metrics: ProcessDetail = ProcessDetail::Basic,
    pub runtime_metrics: bool = false,
}

#[derive(Args, Debug)]
#[group(skip)]
#[command(next_help_heading = "Process")]
pub struct Options {
    #[arg(long, global = true, add = Variable::Prefixed, value_name = "LEVEL", value_parser = Lenient(LevelFilter::from_str))]
    #[arg(help = "Least severity recorded for the program's own scopes, default info")]
    log_level: Option<Result<Option<LevelFilter>, Refusal>>,
    #[arg(long, global = true, add = Variable::Prefixed, value_name = "SCOPE=LEVEL", value_delimiter = ',', value_parser = Lenient(Directive::from_str))]
    #[arg(help = "Tracing filter directives over the program level, every scope outside the program at warn when unset")]
    log_filter: Vec<Result<Option<Directive>, Refusal>>,
    #[arg(long, global = true, add = Variable::Prefixed, value_name = "TARGET", value_parser = Lenient(value_parser!(Target)))]
    #[arg(help = "Records to a rotating file with warnings as text on standard error, or to standard error alone, default file where no exporter receives them")]
    log_target: Option<Result<Option<Target>, Refusal>>,
    #[arg(long, global = true, add = Variable::Prefixed, value_name = "SIZE", value_parser = Lenient(TypedValueParser::try_map(ByteSize::from_str, |size| NonZero::try_from(size.as_u64()))))]
    #[arg(help = format!("Bytes at which the log file rotates, default {}", ByteSize(Rotation { .. }.bytes.map_or_default(NonZero::get))))]
    log_size: Option<Result<Option<NonZero<u64>>, Refusal>>,
    #[arg(long, global = true, add = Variable::Prefixed, value_name = "SPAN")]
    #[arg(value_parser = Lenient(TypedValueParser::try_map(TypedValueParser::try_map(Span::from_str, |span| span.to_duration(SpanRelativeTo::days_are_24_hours())), Age::try_new)))]
    #[arg(help = format!("Age at which the log file rotates and a rotated file expires, default {:#}", Rotation { .. }.age.map_or_default(Age::into_inner)))]
    log_age: Option<Result<Option<Age>, Refusal>>,
    #[arg(long, global = true, add = Variable::Prefixed, value_name = "COUNT", value_parser = Lenient(NonZero::<usize>::from_str))]
    #[arg(help = format!("Rotated log files kept, oldest removed first, default {}", Rotation { .. }.files.map_or_default(NonZero::get)))]
    log_files: Option<Result<Option<NonZero<usize>>, Refusal>>,

    #[arg(long, global = true, add = Variable::Standard, env = "OTEL_SERVICE_NAME", value_name = "NAME", help = "Service name over program defaults and OTEL_RESOURCE_ATTRIBUTES")]
    service_name: Option<String>,
    #[arg(long, global = true, add = Variable::Standard, env = "OTEL_PROPAGATORS", value_name = "PROPAGATORS", value_delimiter = ',', value_parser = Lenient(value_parser!(Propagator)))]
    #[arg(help = "Propagators injecting and extracting context, W3C trace context and baggage when unset")]
    propagators: Vec<Result<Option<Propagator>, Refusal>>,
    #[arg(long, global = true, add = Variable::Standard, env = "OTEL_TRACES_EXPORTER", value_name = "EXPORTER", value_parser = Lenient(value_parser!(Exporter)))]
    #[arg(help = "Exporter receiving spans, otlp when unset beside an OTLP endpoint")]
    traces_exporter: Option<Result<Option<Exporter>, Refusal>>,
    #[arg(long, global = true, add = Variable::Standard, env = "OTEL_METRICS_EXPORTER", value_name = "EXPORTER", value_parser = Lenient(value_parser!(Exporter)))]
    #[arg(help = "Exporter receiving metrics, otlp when unset beside an OTLP endpoint")]
    metrics_exporter: Option<Result<Option<Exporter>, Refusal>>,
    #[arg(long, global = true, add = Variable::Standard, env = "OTEL_LOGS_EXPORTER", value_name = "EXPORTER", value_parser = Lenient(value_parser!(Exporter)))]
    #[arg(help = "Exporter receiving log records, otlp when unset beside an OTLP endpoint")]
    logs_exporter: Option<Result<Option<Exporter>, Refusal>>,
    #[arg(long, global = true, add = Variable::Standard, env = "OTEL_SDK_DISABLED", value_name = "BOOL", value_parser = Lenient(|text: &str| text.to_ascii_lowercase().parse::<bool>()))]
    #[arg(help = "Disable every signal's exporter")]
    sdk_disabled: Option<Result<Option<bool>, Refusal>>,

    #[command(flatten)]
    parent: Parent,
}

impl Options {
    #[must_use]
    pub fn exported(variable: &str) -> bool { variable.starts_with("OTEL_") }

    pub async fn instrumented<W, L, T, E>(
        self,
        command: &Command,
        program: Program,
        directory: Option<Utf8PathBuf>,
        stderr: W,
        layer: L,
        work: impl AsyncFnOnce(Filter, Context) -> Result<T, NEVec<E>>,
    ) -> Result<T, Either<NEVec<ObservabilityError>, NEVec<E>>>
    where
        W: MakeWriter,
        L: Layer,
        E: Error + 'static,
    {
        fn stated<T>(value: Option<Result<Option<T>, Refusal>>, refused: &mut Vec<Refusal>) -> Option<T> {
            match value? {
                Ok(value) => value,
                Err(refusal) => {
                    refused.push(refusal);
                    None
                }
            }
        }

        fn written<S, W>(json: &Json, target: Option<Target>, file: Option<&Arc<Appender>>, stderr: W) -> impl layer::Layer<S> + Send + Sync + 'static
        where
            S: Subscriber + for<'span> LookupSpan<'span>,
            W: MakeWriter,
        {
            let shown = filter_fn(|metadata| *metadata.level() <= Level::WARN && metadata.name() != PANIC);
            let text = (target.is_none() || file.is_some())
                .then(|| layer::Layer::with_filter(fmt::layer().without_time().with_ansi(AutoStream::choice(&io::stderr()) != ColorChoice::Never).with_writer(stderr.clone()), shown));
            let file = file.cloned();
            let records = target.map(|_| {
                json.writing(move |metadata, line| match file.as_deref() {
                    Some(file) => file.append(mem::take(line)),
                    None => stderr.make_writer_for(metadata).write_all(line),
                })
            });
            layer::Layer::with_filter(layer::Layer::and_then(records, text), export::diagnostics())
        }

        fn reported<F>(errors: &NEVec<F>)
        where F: Error + 'static {
            errors.into_iter().for_each(|error| {
                let chain = error.source().map(|_| field::display(Report::new(error).pretty(true).show_backtrace(true)));
                tracing::error!({ EXCEPTION_TYPE } = any::type_name::<F>(), { EXCEPTION_MESSAGE } = %Report::new(error), { EXCEPTION_STACKTRACE } = chain, "command failed");
            });
        }

        fn stopped((providers, local): (Providers, Dispatch)) {
            const LIMIT: Duration = Duration::from_millis(500);
            providers.shutdown(LIMIT).unwrap_or_else(|errors| {
                dispatcher::with_default(&local, || errors.iter().for_each(|error| tracing::warn!({ EXCEPTION_MESSAGE } = %Report::new(error), "telemetry not delivered")));
            });
        }

        let (Program { scopes, level, attributes, mut refused, process_metrics, runtime_metrics }, bounds) = (program, Rotation { .. });
        let level = stated(self.log_level, &mut refused).unwrap_or(level);
        let directives = Vec::from_iter(self.log_filter.into_iter().filter_map(|directive| stated(Some(directive), &mut refused)));
        let rotation = Rotation {
            bytes: stated(self.log_size, &mut refused).or(bounds.bytes),
            age: stated(self.log_age, &mut refused).or(bounds.age),
            files: stated(self.log_files, &mut refused).or(bounds.files),
        };
        let mut named = self.propagators.into_iter().filter_map(|propagator| stated(Some(propagator), &mut refused)).peekable();
        let defaults = named.peek().is_none().then_some([Propagator::TraceContext, Propagator::Baggage]);
        let composed = defaults
            .into_iter()
            .flatten()
            .chain(named)
            .unique()
            .filter_map(|propagator| -> Option<Box<dyn TextMapPropagator + Send + Sync>> {
                match propagator {
                    Propagator::TraceContext => Some(Box::new(TraceContextPropagator::new())),
                    Propagator::Baggage => Some(Box::new(BaggagePropagator::new())),
                    Propagator::None => None,
                }
            })
            .collect();
        let enabled = stated(self.sdk_disabled, &mut refused) != Some(true);
        let signals =
            [(self.traces_exporter, OTEL_EXPORTER_OTLP_TRACES_ENDPOINT), (self.metrics_exporter, OTEL_EXPORTER_OTLP_METRICS_ENDPOINT), (self.logs_exporter, OTEL_EXPORTER_OTLP_LOGS_ENDPOINT)];
        let exported = EnumMap::from_array(signals.map(|(exporter, endpoint)| {
            let addressed = || [endpoint, OTEL_EXPORTER_OTLP_ENDPOINT].into_iter().filter_map(env::var_os).any(|url| !url.is_empty());
            stated(exporter, &mut refused).map_or_else(addressed, |exporter| exporter == Exporter::Otlp) && enabled
        }));
        let described = [KeyValue::new(SERVICE_NAME, command.get_name().to_owned())];
        let versioned = command.get_version().map(|version| KeyValue::new(SERVICE_VERSION, version.to_owned()));
        let resource = export::resource(exported, iter::chain(described, versioned).chain(attributes)).with_attributes(self.service_name.map(|name| KeyValue::new(SERVICE_NAME, name))).build();

        let json = Json::new(|key| resource.get(key));
        let target = stated(self.log_target, &mut refused).or_else(|| (!exported[Signal::Logs]).then_some(Target::File));
        let file = directory.filter(|_| target == Some(Target::File)).map(|directory| {
            let writer = Writer::Pending { path: directory.join(format!("{}.log", command.get_name())), rotation };
            DropGuard::new(Arc::new(Appender(Mutex::new(writer))), Appender::flushed)
        });
        let local = Dispatch::new(tracing_subscriber::registry().with(LevelFilter::WARN).with(written(&json, target, file.as_deref(), stderr.clone())));
        let scoped = dispatcher::set_default(&local);

        let started = (try bikeshed Result<_, NEVec<ObservabilityError>> {
            (target != Some(Target::File) || file.is_some()).ok_or(ObservabilityError::Folder)?;
            let settings = FilterSettings { scopes, directives, level: Mutex::new(level) };
            let (filtered, handle) = reload::Layer::new(settings.directed(level)?);
            let filter = Filter { handle, settings: Arc::new(settings) };
            let providers = Providers::otlp(exported, &resource)?;
            let exporting = exported.values().any(|&signal| signal).then(|| DropGuard::new((providers.clone(), local.clone()), stopped as fn(_)));
            let records = tracing_subscriber::registry().with(filtered).with(layer).with(written(&json, target, file.as_deref(), stderr)).with(providers.layer());
            subscriber::set_global_default(records).map_err(ObservabilityError::Dispatch)?;
            LogTracer::init().map_err(ObservabilityError::Forward)?;
            global::set_tracer_provider(providers.tracer.clone());
            let propagator = TextMapCompositePropagator::new(composed);
            let parent = propagator.extract_with_context(&Context::new(), &self.parent);
            global::set_text_map_propagator(propagator);
            providers.meter.iter().for_each(|meter| {
                global::set_meter_provider(meter.clone());
                runtime_metrics.then(opentelemetry_instrumentation_tokio::observe_current_runtime);
                metrics::process(meter, process_metrics, || [process::id()]).map_or_else(|error| tracing::warn!({ EXCEPTION_MESSAGE } = %Report::new(&error), "process metrics unavailable"), drop);
            });
            let abort = cfg!(panic = "abort").then(|| (exporting.as_deref().cloned(), file.as_deref().cloned()));
            let hook = record_panics(move || {
                abort.iter().for_each(|(exports, appender)| {
                    exports.iter().cloned().for_each(stopped);
                    appender.iter().cloned().for_each(Appender::flushed);
                });
            });
            (filter, parent, exporting, hook)
        })
        .inspect_err(reported);
        drop(scoped);
        let (filter, parent, exporting, hook) = started.map_err(Either::Left)?;

        refused.iter().for_each(|Refusal { setting, error }| {
            let (value, accepted) = (error.get(ContextKind::InvalidValue).map(field::display), error.get(ContextKind::ValidValue).map(field::display));
            tracing::warn!(setting = setting.as_deref(), value, accepted, { EXCEPTION_MESSAGE } = error.source().map(|source| field::display(Report::new(source))), "setting ignored, default stands");
        });
        let active = parent.clone();
        let worked = async move { work(filter, parent).await.inspect_err(reported) }.with_context(active).await;

        drop(hook);
        match (exporting, file) {
            (None, None) => Ok(()),
            (exporting, file) =>
                task::spawn_blocking(move || {
                    drop(exporting);
                    drop(file);
                })
                .await,
        }
        .unwrap_or_else(|failure| panic::resume_unwind(failure.into_panic()));
        worked.map_err(Either::Right)
    }
}

// --- [LOG_WRITING]

#[derive(Debug)]
enum Writer {
    Pending { path: Utf8PathBuf, rotation: Rotation },
    Running { lines: SyncSender<Vec<u8>>, worker: JoinHandle<io::Result<()>> },
    Closed,
}

#[derive(Debug)]
struct Appender(Mutex<Writer>);

impl Appender {
    fn append(&self, record: Vec<u8>) -> io::Result<()> {
        const QUEUE: usize = 1_024;
        let lines = {
            let mut state = self.0.lock();
            match &*state {
                Writer::Pending { path, rotation } => {
                    let mut file = RotatingFile::open(path.clone(), *rotation)?;
                    let (lines, incoming) = mpsc::sync_channel::<Vec<u8>>(QUEUE);
                    let worker = thread::Builder::new().spawn(move || {
                        let _dispatch = dispatcher::set_default(&Dispatch::none());
                        let failure = incoming.into_iter().filter_map(|line| file.write_all(&line).err()).reduce(|first, _| first);
                        failure.map_or(file.flush(), Err)
                    })?;
                    *state = Writer::Running { lines: lines.clone(), worker };
                    Ok(lines)
                }
                Writer::Running { lines, .. } => Ok(lines.clone()),
                Writer::Closed => Err(io::ErrorKind::BrokenPipe),
            }
        }?;
        lines.send(record).map_err(|source| io::Error::new(io::ErrorKind::BrokenPipe, source))
    }

    fn flushed(self: Arc<Self>) {
        let writer = self.0.replace(Writer::Closed);
        let drained = match writer {
            Writer::Running { lines, worker } if worker.thread().id() != thread::current().id() => {
                drop(lines);
                worker.join().unwrap_or_else(|_| Err(io::Error::other("log writer thread panicked")))
            }
            Writer::Pending { .. } | Writer::Running { .. } | Writer::Closed => Ok(()),
        };
        drained.unwrap_or_else(|error| {
            writeln!(io::stderr().lock(), "cannot write log record: {}", Report::new(&error)).unwrap_or_else(|source| {
                tracing::error!({ EXCEPTION_MESSAGE } = %Report::new(&error), stderr = %Report::new(&source), "cannot write log record");
            });
        });
    }
}

// --- [LOG_FILTERING]

#[derive(Debug)]
struct FilterSettings {
    scopes: Vec<(&'static str, Option<LevelFilter>)>,
    directives: Vec<Directive>,
    level: Mutex<LevelFilter>,
}

impl FilterSettings {
    fn directed(&self, level: LevelFilter) -> Result<EnvFilter, ObservabilityError> {
        let own = self.scopes.iter().map(|&(scope, fixed)| format!("{scope}={}", fixed.unwrap_or(level)).parse::<Directive>().map_err(|source| ObservabilityError::Scope { scope, source }));
        own.chain(self.directives.iter().cloned().map(Ok)).try_fold(EnvFilter::default().add_directive(LevelFilter::WARN.into()), |filter, directive| Ok(filter.add_directive(directive?)))
    }
}

#[derive(Clone, Debug)]
pub struct Filter {
    handle: reload::Handle<EnvFilter, Registry>,
    settings: Arc<FilterSettings>,
}

impl Filter {
    #[must_use]
    pub fn level(&self) -> LevelFilter { self.settings.level.get_cloned() }

    pub fn reload(&self, level: LevelFilter) -> Result<(), ObservabilityError> {
        let filter = self.settings.directed(level)?;
        self.handle
            .modify(|held| {
                *held = filter;
                self.settings.level.set(level);
            })
            .map_err(Into::into)
    }
}
