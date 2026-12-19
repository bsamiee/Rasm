use core::cell::OnceCell;
use core::error::Error;
use core::mem::DropGuard;
use core::num::NonZero;
use core::str::FromStr as _;
use core::sync::atomic::{AtomicBool, Ordering};
use core::time::Duration;
use core::{any, iter};
use std::collections::HashMap;
use std::error::Report;
use std::ffi::OsStr;
use std::io::Write as _;
use std::panic::{self, PanicHookInfo};
use std::sync::Arc;
use std::sync::mpsc::{self, SyncSender};
use std::sync::nonpoison::Mutex;
use std::thread::{self, JoinHandle};
use std::{io, process};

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
use opentelemetry::propagation::{TextMapCompositePropagator, TextMapPropagator};
use opentelemetry::{Context, KeyValue, global};
use opentelemetry_sdk::propagation::{BaggagePropagator, TraceContextPropagator};
use opentelemetry_semantic_conventions::attribute::{EXCEPTION_MESSAGE, EXCEPTION_STACKTRACE, EXCEPTION_TYPE, SERVICE_NAME, SERVICE_VERSION};
use tokio::task;
use tracing::{Dispatch, Level, Subscriber, dispatcher, field, subscriber};
use tracing_log::LogTracer;
use tracing_subscriber::filter::{Directive, LevelFilter, filter_fn};
use tracing_subscriber::layer::{self, Layered, SubscriberExt as _};
use tracing_subscriber::registry::LookupSpan;
use tracing_subscriber::{EnvFilter, Registry, fmt, reload};

use crate::events::{PANIC, panicked};
use crate::export::{self, Providers};
use crate::logs::Json;
use crate::rotation::{Age, RotatingFile, Rotation};
use crate::{ObservabilityError, metrics};

// --- [TYPES] ---------------------------------------------------------------------------

pub trait MakeWriter = for<'writer> fmt::MakeWriter<'writer> + Clone + Send + Sync + 'static;

pub trait Layer = layer::Layer<Layered<reload::Layer<EnvFilter, Registry>, Registry>> + Send + Sync + 'static;

#[derive(Clone, Copy, Debug)]
pub enum Variable {
    Prefixed,
    Standard,
}

impl clap::builder::ArgExt for Variable {}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, ValueEnum)]
enum Target {
    #[default]
    File,
    Stderr,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, ValueEnum)]
#[value(rename_all = "lowercase")]
enum Exporter {
    None,
    Otlp,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, ValueEnum)]
#[value(rename_all = "lowercase")]
enum Propagator {
    TraceContext,
    Baggage,
    None,
}

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug)]
pub struct Program {
    pub scopes: Vec<(&'static str, Option<LevelFilter>)>,
    pub level: LevelFilter = LevelFilter::INFO,
    pub attributes: Vec<KeyValue> = Vec::new(),
    pub refused: Vec<Refusal> = Vec::new(),
}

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
    #[arg(help = "Records to a rotating file with warnings as text on standard error, or to standard error alone, default file")]
    log_target: Option<Result<Option<Target>, Refusal>>,
    #[arg(long, global = true, add = Variable::Prefixed, value_name = "SIZE", value_parser = Lenient(TypedValueParser::try_map(ByteSize::from_str, |size| NonZero::try_from(size.as_u64()))))]
    #[arg(help = format!("Bytes at which the log file rotates, default {}", ByteSize(Rotation { .. }.bytes.get())))]
    log_size: Option<Result<Option<NonZero<u64>>, Refusal>>,
    #[arg(long, global = true, add = Variable::Prefixed, value_name = "SPAN")]
    #[arg(value_parser = Lenient(TypedValueParser::try_map(TypedValueParser::try_map(Span::from_str, |span| span.to_duration(SpanRelativeTo::days_are_24_hours())), Age::try_new)))]
    #[arg(help = format!("Age at which the log file rotates and a rotated file expires, default {:#}", *Rotation { .. }.age))]
    log_age: Option<Result<Option<Age>, Refusal>>,
    #[arg(long, global = true, add = Variable::Prefixed, value_name = "COUNT", value_parser = Lenient(NonZero::<usize>::from_str))]
    #[arg(help = format!("Rotated log files kept, oldest removed first, default {}", Rotation { .. }.files))]
    log_files: Option<Result<Option<NonZero<usize>>, Refusal>>,
    #[arg(long, global = true, add = Variable::Standard, env = "OTEL_SERVICE_NAME", value_name = "NAME", help = "Service name over program defaults and OTEL_RESOURCE_ATTRIBUTES")]
    service_name: Option<String>,
    #[arg(long, global = true, add = Variable::Standard, env = "OTEL_PROPAGATORS", value_name = "PROPAGATORS", value_delimiter = ',', value_parser = Lenient(value_parser!(Propagator)))]
    #[arg(help = "Propagators injecting and extracting context, W3C trace context and baggage when unset")]
    propagators: Vec<Result<Option<Propagator>, Refusal>>,
    #[arg(long, global = true, add = Variable::Standard, env = "OTEL_TRACES_EXPORTER", value_name = "EXPORTER", value_parser = Lenient(value_parser!(Exporter)))]
    #[arg(help = "Exporter receiving spans, none when unset")]
    traces_exporter: Option<Result<Option<Exporter>, Refusal>>,
    #[arg(long, global = true, add = Variable::Standard, env = "OTEL_METRICS_EXPORTER", value_name = "EXPORTER", value_parser = Lenient(value_parser!(Exporter)))]
    #[arg(help = "Exporter receiving metrics, none when unset")]
    metrics_exporter: Option<Result<Option<Exporter>, Refusal>>,
    #[arg(long, global = true, add = Variable::Standard, env = "OTEL_LOGS_EXPORTER", value_name = "EXPORTER", value_parser = Lenient(value_parser!(Exporter)))]
    #[arg(help = "Exporter receiving log records, none when unset")]
    logs_exporter: Option<Result<Option<Exporter>, Refusal>>,
    #[arg(long, global = true, add = Variable::Standard, env = "OTEL_SDK_DISABLED", value_name = "BOOL", value_parser = Lenient(|text: &str| text.to_ascii_lowercase().parse::<bool>()))]
    #[arg(help = "Disable every signal's exporter")]
    sdk_disabled: Option<Result<Option<bool>, Refusal>>,
    #[arg(long, global = true, hide = true, env, add = Variable::Standard)]
    traceparent: Option<String>,
    #[arg(long, global = true, hide = true, env, add = Variable::Standard)]
    tracestate: Option<String>,
    #[arg(long, global = true, hide = true, env, add = Variable::Standard)]
    baggage: Option<String>,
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
        fn written<S, W>(json: &Json, file: Option<&Arc<Appender>>, stderr: W) -> impl layer::Layer<S> + Send + Sync + 'static
        where
            S: Subscriber + for<'span> LookupSpan<'span>,
            W: MakeWriter,
        {
            let shown = filter_fn(|metadata| *metadata.level() <= Level::WARN && metadata.name() != PANIC);
            let text = file.map(|_| layer::Layer::with_filter(fmt::layer().without_time().with_ansi(AutoStream::choice(&io::stderr()) != ColorChoice::Never).with_writer(stderr.clone()), shown));
            let file = file.cloned();
            let records = json.writing(move |metadata, line| match file.as_deref() {
                Some(file) => file.append(line),
                None => stderr.make_writer_for(metadata).write_all(line),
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
            const LIMIT: Duration = Duration::from_millis(900);
            providers.shutdown(LIMIT).unwrap_or_else(|errors| dispatcher::with_default(&local, || reported(&errors)));
        }
        let (Program { scopes, level, attributes, mut refused }, bounds) = (program, Rotation { .. });
        let level = stated(self.log_level, &mut refused).unwrap_or(level);
        let directives = Vec::from_iter(self.log_filter.into_iter().filter_map(|directive| stated(Some(directive), &mut refused)));
        let rotation = Rotation {
            bytes: stated(self.log_size, &mut refused).unwrap_or(bounds.bytes),
            age: stated(self.log_age, &mut refused).unwrap_or(bounds.age),
            files: stated(self.log_files, &mut refused).unwrap_or(bounds.files),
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
        let exported = EnumMap::from_array([self.traces_exporter, self.metrics_exporter, self.logs_exporter].map(|exporter| stated(exporter, &mut refused) == Some(Exporter::Otlp) && enabled));
        let described = [KeyValue::new(SERVICE_NAME, command.get_name().to_owned())];
        let versioned = command.get_version().map(|version| KeyValue::new(SERVICE_VERSION, version.to_owned()));
        let resource = export::resource(exported, iter::chain(described, versioned).chain(attributes)).with_attributes(self.service_name.map(|name| KeyValue::new(SERVICE_NAME, name))).build();
        let json = Json::new(|key| resource.get(key));
        let target = stated(self.log_target, &mut refused).unwrap_or_default();
        let file = directory
            .filter(|_| target == Target::File)
            .map(|directory| DropGuard::new(Arc::new(Appender { directory, program: command.get_name().to_owned(), rotation, writer: Mutex::new(Some(OnceCell::new())) }), Appender::flushed));
        let fields = [(stringify!(traceparent), self.traceparent), (stringify!(tracestate), self.tracestate), (stringify!(baggage), self.baggage)];
        let carrier = HashMap::<_, _>::from_iter(fields.into_iter().filter_map(|(name, value)| Some((name.to_owned(), value?))));
        let local = Dispatch::new(tracing_subscriber::registry().with(LevelFilter::WARN).with(written(&json, file.as_deref(), stderr.clone())));
        let scoped = dispatcher::set_default(&local);
        let started = (try bikeshed Result<_, NEVec<ObservabilityError>> {
            (target == Target::Stderr || file.is_some()).ok_or(ObservabilityError::Folder)?;
            let (filtered, handle) = reload::Layer::new(Filter::directed(&scopes, &directives, level)?);
            let filter = Filter { handle, scopes: scopes.into(), directives: directives.into(), level: Arc::new(Mutex::new(level)) };
            let providers = Providers::otlp(exported, &resource)?;
            let exporting = exported.values().any(|&signal| signal).then(|| DropGuard::new((providers.clone(), local.clone()), stopped as fn(_)));
            let records = tracing_subscriber::registry().with(filtered).with(layer).with(written(&json, file.as_deref(), stderr)).with(providers.layer());
            subscriber::set_global_default(records).map_err(|_| ObservabilityError::Dispatch)?;
            LogTracer::init().map_err(|_| ObservabilityError::Forward)?;
            global::set_tracer_provider(providers.tracer.clone());
            let propagator = TextMapCompositePropagator::new(composed);
            let parent = propagator.extract(&carrier);
            global::set_text_map_propagator(propagator);
            providers.meter.iter().for_each(|meter| {
                global::set_meter_provider(meter.clone());
                opentelemetry_instrumentation_tokio::observe_current_runtime();
                metrics::process(meter, || [process::id()]).map_or_else(|error| tracing::warn!({ EXCEPTION_MESSAGE } = %Report::new(&error), "process metrics unavailable"), drop);
            });
            let (exports, appender) = cfg!(panic = "abort").then(|| (exporting.as_deref().cloned(), file.as_deref().cloned())).unzip();
            let armed = Arc::new(AtomicBool::new(true));
            let active = armed.clone();
            let previous = Arc::<dyn Fn(&PanicHookInfo<'_>) + Send + Sync>::from(panic::take_hook());
            let chained = previous.clone();
            panic::set_hook(Box::new(move |info| {
                active.load(Ordering::Relaxed).then(|| {
                    panicked(info);
                    exports.iter().flatten().cloned().for_each(stopped);
                    appender.iter().flatten().cloned().for_each(Appender::flushed);
                });
                chained(info);
            }));
            let hook = DropGuard::new(previous, move |previous| {
                armed.store(false, Ordering::Relaxed);
                (!thread::panicking()).then(|| panic::set_hook(Box::new(move |info| previous(info))));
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
        let worked = work(filter, parent).await.inspect_err(reported);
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

// --- [SERVICES] ------------------------------------------------------------------------

#[derive(Debug)]
struct Appender {
    directory: Utf8PathBuf,
    program: String,
    rotation: Rotation,
    writer: Mutex<Option<OnceCell<Writer>>>,
}

#[derive(Debug)]
struct Writer {
    lines: SyncSender<Vec<u8>>,
    worker: JoinHandle<Option<io::Error>>,
}

impl Appender {
    fn append(&self, record: &[u8]) -> io::Result<()> {
        const QUEUE: usize = 1_024;
        let state = self.writer.lock();
        let writer = state.as_ref().ok_or(io::ErrorKind::BrokenPipe)?.get_or_try_init(|| -> io::Result<Writer> {
            let mut file = RotatingFile::open(&self.directory, &self.program, self.rotation)?;
            let (lines, incoming) = mpsc::sync_channel::<Vec<u8>>(QUEUE);
            let worker = thread::Builder::new().spawn(move || {
                let failure = incoming.into_iter().filter_map(|line| file.write_all(&line).err()).reduce(|first, _| first);
                failure.or(file.flush().err())
            })?;
            Ok(Writer { lines, worker })
        })?;
        writer.lines.send(record.to_vec()).map_err(|source| io::Error::new(io::ErrorKind::BrokenPipe, source))
    }

    fn flushed(self: Arc<Self>) {
        let writer = self.writer.lock().take().and_then(OnceCell::into_inner);
        writer.into_iter().for_each(|Writer { lines, worker }| {
            drop(lines);
            worker.join().ok().flatten().into_iter().for_each(|error| {
                writeln!(io::stderr().lock(), "cannot write log record: {}", Report::new(&error)).unwrap_or_else(|source| {
                    tracing::error!({ EXCEPTION_MESSAGE } = %Report::new(&error), stderr = %Report::new(&source), "cannot write log record");
                });
            });
        });
    }
}

#[derive(Clone, Debug)]
pub struct Filter {
    handle: reload::Handle<EnvFilter, Registry>,
    scopes: Arc<[(&'static str, Option<LevelFilter>)]>,
    directives: Arc<[Directive]>,
    level: Arc<Mutex<LevelFilter>>,
}

impl Filter {
    fn directed(scopes: &[(&'static str, Option<LevelFilter>)], directives: &[Directive], level: LevelFilter) -> Result<EnvFilter, ObservabilityError> {
        let own = scopes.iter().map(|&(scope, fixed)| format!("{scope}={}", fixed.unwrap_or(level)).parse::<Directive>().map_err(|source| ObservabilityError::Scope { scope, source }));
        own.chain(directives.iter().cloned().map(Ok)).try_fold(EnvFilter::default().add_directive(LevelFilter::WARN.into()), |filter, directive| Ok(filter.add_directive(directive?)))
    }

    #[must_use]
    pub fn level(&self) -> LevelFilter { self.level.get_cloned() }

    pub fn reload(&self, level: LevelFilter) -> Result<(), ObservabilityError> {
        Self::directed(&self.scopes, &self.directives, level).and_then(|filter| self.level.with_mut(|held| self.handle.reload(filter).map(|()| *held = level).map_err(ObservabilityError::Reload)))
    }
}
