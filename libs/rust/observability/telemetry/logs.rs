use core::error::{self, Error};
use core::fmt;
use core::sync::atomic::{AtomicBool, Ordering};
use std::backtrace::Backtrace;
use std::error::Report;
use std::io::{self, Write as _};
use std::process;
use std::sync::nonpoison::{Mutex, WouldBlock};
use std::sync::{Arc, OnceLock};

use indexmap::IndexMap;
use jiff::Timestamp;
use opentelemetry::logs::Severity;
use opentelemetry::trace::{SpanContext, SpanId, TraceContextExt as _, TraceId};
use opentelemetry::{Context, Key};
use opentelemetry_semantic_conventions::attribute::{CODE_FILE_PATH, CODE_LINE_NUMBER, EXCEPTION_STACKTRACE, PROCESS_PID, SERVICE_NAME, SERVICE_VERSION};
use serde::Serialize;
use serde_json::Value;
use serde_with::hex::Hex;
use serde_with::{DisplayFromStr, serde_as, skip_serializing_none};
use tracing::dispatcher::WeakDispatch;
use tracing::field::{self, Field, Visit};
use tracing_core::{Dispatch, Event, Level, Metadata, Subscriber};
use tracing_log::NormalizeEvent as _;
use tracing_subscriber::fmt::MakeWriter;
use tracing_subscriber::registry::LookupSpan;
use tracing_subscriber::{Layer, layer};

use crate::events::PANIC;

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Default)]
struct Fields {
    body: Option<FieldValue>,
    attributes: IndexMap<Key, FieldValue>,
    forwarded: bool,
}

#[derive(Serialize)]
#[serde(untagged)]
enum FieldValue {
    Signed(i128),
    Unsigned(u128),
    Float(f64),
    Bool(bool),
    Text(String),
    Bytes(Vec<u8>),
}

impl Fields {
    fn record(&mut self, field: &Field, value: FieldValue) {
        match field.name() {
            "message" => self.body = Some(value),
            name if self.forwarded && name.starts_with("log.") => {}
            name => drop(self.attributes.insert(Key::from_static_str(name), value)),
        }
    }
}

macro_rules! held {
    ($($method:ident($value:ty) => $convert:expr),+ $(,)?) => {$(
        fn $method(&mut self, field: &Field, value: $value) { self.record(field, ($convert)(value)); }
    )+};
}

impl Visit for Fields {
    held!(
        record_i64(i64) => |value| FieldValue::Signed(i128::from(value)),
        record_i128(i128) => FieldValue::Signed,
        record_u64(u64) => |value| FieldValue::Unsigned(u128::from(value)),
        record_u128(u128) => FieldValue::Unsigned,
        record_f64(f64) => FieldValue::Float,
        record_bool(bool) => FieldValue::Bool,
        record_str(&str) => |value: &str| FieldValue::Text(value.to_owned()),
        record_bytes(&[u8]) => |value: &[u8]| FieldValue::Bytes(value.to_vec()),
    );

    fn record_error(&mut self, field: &Field, value: &(dyn Error + 'static)) {
        (value.source().is_some() || error::request_ref::<Backtrace>(value).is_some()).then(|| {
            self.attributes.entry(Key::from_static_str(EXCEPTION_STACKTRACE)).or_insert_with(|| FieldValue::Text(Report::new(value).pretty(true).show_backtrace(true).to_string()));
        });
        self.record_debug(field, &field::display(value));
    }

    fn record_debug(&mut self, field: &Field, value: &dyn fmt::Debug) { self.record(field, FieldValue::Text(format!("{value:?}"))); }
}

#[skip_serializing_none]
#[serde_as]
#[derive(Serialize)]
struct Record<'event> {
    timestamp: Timestamp,
    severity_text: &'static str,
    severity_number: u8,
    body: Option<FieldValue>,
    scope: &'event str,
    #[serde_as(as = "Option<DisplayFromStr>")]
    trace_id: Option<TraceId>,
    #[serde_as(as = "Option<DisplayFromStr>")]
    span_id: Option<SpanId>,
    #[serde_as(as = "Option<Hex>")]
    trace_flags: Option<[u8; 1]>,
    #[serde_as(as = "IndexMap<DisplayFromStr, _>")]
    #[serde(skip_serializing_if = "IndexMap::is_empty")]
    attributes: IndexMap<Key, FieldValue>,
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
        W: Fn(&Metadata<'_>, &mut Vec<u8>) -> io::Result<()> + Send + Sync + 'static,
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
    W: Fn(&Metadata<'_>, &mut Vec<u8>) -> io::Result<()> + 'static,
{
    fn on_register_dispatch(&self, subscriber: &Dispatch) { drop(self.dispatch.set(subscriber.downgrade())); }

    fn on_event(&self, event: &Event<'_>, ctx: layer::Context<'_, S>) {
        let normalized = event.normalized_metadata();
        let metadata = normalized.as_ref().unwrap_or_else(|| event.metadata());
        let mut fields = Fields { forwarded: normalized.is_some(), ..Fields::default() };
        event.record(&mut fields);
        let severity = match *metadata.level() {
            _ if metadata.name() == PANIC => Severity::Fatal,
            Level::TRACE => Severity::Trace,
            Level::DEBUG => Severity::Debug,
            Level::INFO => Severity::Info,
            Level::WARN => Severity::Warn,
            Level::ERROR => Severity::Error,
        };
        (severity != Severity::Fatal && *metadata.level() <= Level::WARN).then(|| {
            metadata.file().into_iter().for_each(|file| {
                fields.attributes.entry(Key::from_static_str(CODE_FILE_PATH)).or_insert_with(|| FieldValue::Text(file.to_owned()));
            });
            metadata.line().into_iter().for_each(|line| {
                fields.attributes.entry(Key::from_static_str(CODE_LINE_NUMBER)).or_insert_with(|| FieldValue::Unsigned(u128::from(line)));
            });
        });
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
            serde_json::to_writer(&mut *line, &record)?;
            line.push(b'\n');
            (self.write)(metadata, line)
        };
        match self.line.try_lock() {
            Ok(mut line) => write(&mut line),
            Err(WouldBlock) => write(&mut Vec::new()),
        }
        .unwrap_or_else(|source| {
            (source.kind() != io::ErrorKind::BrokenPipe && self.stderr.load(Ordering::Relaxed)).then(|| {
                writeln!(io::stderr().lock(), "cannot write log record: {}", Report::new(&source)).unwrap_or_else(|failure| {
                    self.stderr.fetch_and(failure.kind() != io::ErrorKind::BrokenPipe, Ordering::Relaxed);
                });
            });
        });
    }
}
