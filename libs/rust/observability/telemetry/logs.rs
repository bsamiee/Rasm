use core::error::{self, Error};
use core::fmt;
use core::sync::atomic::{AtomicBool, Ordering};
use std::backtrace::Backtrace;
use std::error::Report;
use std::io::{self, Write as _};
use std::process;
use std::sync::nonpoison::{Mutex, WouldBlock};
use std::sync::{Arc, OnceLock};

use jiff::Timestamp;
use opentelemetry::logs::Severity;
use opentelemetry::trace::{SpanContext, SpanId, TraceContextExt as _, TraceId};
use opentelemetry::{Context, Key};
use opentelemetry_semantic_conventions::attribute::{CODE_FILE_PATH, CODE_LINE_NUMBER, EXCEPTION_MESSAGE, EXCEPTION_STACKTRACE, PROCESS_PID, SERVICE_NAME, SERVICE_VERSION};
use serde::Serialize;
use serde_json::{Map, Value};
use serde_with::hex::Hex;
use serde_with::{DisplayFromStr, serde_as, skip_serializing_none};
use tracing::dispatcher::WeakDispatch;
use tracing::field::{self, Field, Visit};
use tracing_core::{Dispatch, Event, Level, Metadata, Subscriber};
use tracing_log::NormalizeEvent as _;
use tracing_subscriber::fmt::MakeWriter;
use tracing_subscriber::registry::LookupSpan;
use tracing_subscriber::{Layer, layer};

use crate::PANIC;

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Default)]
struct Fields {
    body: Option<Value>,
    attributes: Map<String, Value>,
}

impl Fields {
    fn record(&mut self, field: &Field, value: Value) {
        match field.name() {
            "message" => self.body = Some(value),
            forwarded if forwarded.starts_with("log.") => {}
            name => drop(self.attributes.insert(name.to_owned(), value)),
        }
    }
}

macro_rules! held {
    ($($method:ident: $value:ty),+) => {$(
        fn $method(&mut self, field: &Field, value: $value) { self.record(field, value.into()); }
    )+};
}

impl Visit for Fields {
    held!(record_f64: f64, record_i64: i64, record_u64: u64, record_bool: bool, record_str: &str);

    fn record_error(&mut self, field: &Field, value: &(dyn Error + 'static)) {
        self.attributes.extend(
            (value.source().is_some() || error::request_ref::<Backtrace>(value).is_some())
                .then(|| (EXCEPTION_STACKTRACE.to_owned(), Value::from(Report::new(value).pretty(true).show_backtrace(true).to_string()))),
        );
        self.record_debug(field, &field::display(value));
    }

    fn record_debug(&mut self, field: &Field, value: &dyn fmt::Debug) { self.record(field, format!("{value:?}").into()); }
}

#[skip_serializing_none]
#[serde_as]
#[derive(Serialize)]
struct Record<'event> {
    timestamp: Timestamp,
    severity_text: &'static str,
    severity_number: u8,
    body: Option<Value>,
    scope: &'event str,
    #[serde_as(as = "Option<DisplayFromStr>")]
    trace_id: Option<TraceId>,
    #[serde_as(as = "Option<DisplayFromStr>")]
    span_id: Option<SpanId>,
    #[serde_as(as = "Option<Hex>")]
    trace_flags: Option<[u8; 1]>,
    #[serde(skip_serializing_if = "Map::is_empty")]
    attributes: Map<String, Value>,
    resource: &'event Value,
}

// --- [SERVICES] ------------------------------------------------------------------------

#[derive(Clone, Debug)]
pub struct Json {
    resource: Arc<Value>,
}

impl Json {
    pub fn new(resource: impl Fn(&Key) -> Option<opentelemetry::Value>) -> Self {
        let service = [SERVICE_NAME, SERVICE_VERSION].into_iter().filter_map(|name| Some((name.to_owned(), Value::from(resource(&Key::from_static_str(name))?.as_str().into_owned()))));
        Self { resource: Arc::new(Value::Object(service.chain([(PROCESS_PID.to_owned(), Value::from(process::id()))]).collect())) }
    }

    pub fn layer<S, W>(&self, writer: W) -> impl Layer<S> + Send + Sync + 'static + use<S, W>
    where
        S: Subscriber + for<'span> LookupSpan<'span>,
        W: for<'writer> MakeWriter<'writer> + Send + Sync + 'static,
    {
        self.writing(move |metadata, line| writer.make_writer_for(metadata).write_all(line))
    }

    pub(super) fn writing<S, W>(&self, write: W) -> impl Layer<S> + Send + Sync + 'static + use<S, W>
    where
        S: Subscriber + for<'span> LookupSpan<'span>,
        W: Fn(&Metadata<'_>, &[u8]) -> io::Result<()> + Send + Sync + 'static,
    {
        Located { resource: self.resource.clone(), dispatch: OnceLock::new(), line: Mutex::new(Vec::new()), stderr: AtomicBool::new(true), write }
    }
}

struct Located<W> {
    resource: Arc<Value>,
    dispatch: OnceLock<WeakDispatch>,
    line: Mutex<Vec<u8>>,
    stderr: AtomicBool,
    write: W,
}

impl<S, W> Layer<S> for Located<W>
where
    S: Subscriber + for<'span> LookupSpan<'span>,
    W: Fn(&Metadata<'_>, &[u8]) -> io::Result<()> + 'static,
{
    fn on_register_dispatch(&self, subscriber: &Dispatch) { drop(self.dispatch.set(subscriber.downgrade())); }

    fn on_event(&self, event: &Event<'_>, ctx: layer::Context<'_, S>) {
        let (normalized, mut fields) = (event.normalized_metadata(), Fields::default());
        let metadata = normalized.as_ref().unwrap_or_else(|| event.metadata());
        event.record(&mut fields);
        let severity = match *metadata.level() {
            _ if metadata.name() == PANIC => Severity::Fatal,
            Level::TRACE => Severity::Trace,
            Level::DEBUG => Severity::Debug,
            Level::INFO => Severity::Info,
            Level::WARN => Severity::Warn,
            Level::ERROR => Severity::Error,
        };
        let located =
            (severity != Severity::Fatal && *metadata.level() <= Level::WARN).then(|| [(CODE_FILE_PATH, metadata.file().map(Value::from)), (CODE_LINE_NUMBER, metadata.line().map(Value::from))]);
        fields.attributes.extend(located.into_iter().flatten().filter_map(|(key, value)| Some((key.to_owned(), value?))));
        let context = ctx.event_span(event).and_then(|parent| tracing_opentelemetry::get_otel_context(&parent.id(), &self.dispatch.get()?.upgrade()?)).unwrap_or_else(Context::current);
        let span = context.span();
        let held = Some(span.span_context()).filter(|held| held.is_valid());
        let record = Record {
            timestamp: Timestamp::now(),
            severity_text: severity.name(),
            severity_number: severity as u8,
            body: fields.body,
            scope: metadata.target(),
            trace_id: held.map(SpanContext::trace_id),
            span_id: held.map(SpanContext::span_id),
            trace_flags: held.map(|held| [held.trace_flags().to_u8()]),
            attributes: fields.attributes,
            resource: &self.resource,
        };
        let write = |line: &mut Vec<u8>| {
            line.clear();
            serde_json::to_writer(&mut *line, &record)
                .or_else(|source| {
                    line.clear();
                    serde_json::to_writer(
                        &mut *line,
                        &serde_json::json!({
                            "timestamp": record.timestamp.to_string(),
                            "severity_text": Severity::Error.name(),
                            "severity_number": Severity::Error as u8,
                            "body": "cannot encode log record",
                            "scope": record.scope,
                            "attributes": { EXCEPTION_MESSAGE: source.to_string() },
                            "resource": record.resource,
                        }),
                    )
                })
                .map_err(io::Error::from)
                .and_then(|()| {
                    line.push(b'\n');
                    (self.write)(event.metadata(), line)
                })
        };
        let emitted = match self.line.try_lock() {
            Ok(mut line) => write(&mut line),
            Err(WouldBlock) => write(&mut Vec::new()),
        };
        emitted.unwrap_or_else(|source| {
            (source.kind() != io::ErrorKind::BrokenPipe && self.stderr.load(Ordering::Relaxed)).then(|| {
                writeln!(io::stderr().lock(), "cannot write log record: {}", Report::new(&source)).unwrap_or_else(|failure| {
                    self.stderr.fetch_and(failure.kind() != io::ErrorKind::BrokenPipe, Ordering::Relaxed);
                });
            });
        });
    }
}
