use core::panic::Location;
use std::sync::Arc;
use std::sync::nonpoison::Mutex;
use std::{io, process};

use log::Log as _;
use opentelemetry::trace::{SpanContext, SpanId, TraceContextExt as _, TraceFlags, TraceId, TraceState, TracerProvider as _};
use opentelemetry::{Context, InstrumentationScope};
use opentelemetry_sdk::trace::SdkTracerProvider;
use rasm_telemetry::logs::Json;
use rstest::rstest;
use serde_json::{Value, json};
use tracing::{Level, subscriber};
use tracing_opentelemetry::OpenTelemetrySpanExt as _;
use tracing_subscriber::layer::SubscriberExt as _;

use crate::errors::Failure;

// --- [SERVICES] ------------------------------------------------------------------------

#[derive(Default)]
pub(super) struct Capture(Mutex<Vec<u8>>);

impl io::Write for &Capture {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> { io::Write::write(&mut *self.0.lock(), buf) }

    fn flush(&mut self) -> io::Result<()> { Ok(()) }
}

impl Capture {
    pub(super) fn records(&self) -> serde_json::Result<Vec<Value>> { ndjson(&self.0.lock()) }

    pub(super) fn layer(self: &Arc<Self>) -> impl tracing_subscriber::Layer<tracing_subscriber::Registry> + use<> {
        Json::new(|key| match key.as_str() {
            "service.name" => Some("fixture".into()),
            "service.version" => Some("1.2.3".into()),
            _ => None,
        })
        .layer(self.clone())
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn ndjson(bytes: &[u8]) -> serde_json::Result<Vec<Value>> { bytes.split(|&byte| byte == b'\n').filter(|line| !line.is_empty()).map(serde_json::from_slice).collect() }

#[rstest]
#[case::trace(Level::TRACE, "TRACE", 1, false)]
#[case::debug(Level::DEBUG, "DEBUG", 5, false)]
#[case::info(Level::INFO, "INFO", 9, false)]
#[case::warn(Level::WARN, "WARN", 13, true)]
#[case::error(Level::ERROR, "ERROR", 17, true)]
fn json_has_otlp_severity_body_resource_and_typed_attributes(#[case] level: Level, #[case] text: &str, #[case] number: u8, #[case] located: bool) -> Result<(), Failure> {
    let output = Arc::new(Capture::default());
    let (signed, unsigned, ratio, enabled, label) = (-3_i64, 31_u64, 0.125_f64, true, "café");
    subscriber::with_default(tracing_subscriber::registry().with(output.layer()), || {
        macro_rules! emit {
            ($($level:ident),+) => {
                match level {
                    $(Level::$level => tracing::event!(target: "fixture::scope", Level::$level, { signed, unsigned, ratio, enabled, label }, "a line\nwith escapes"),)+
                }
            };
        }
        emit!(TRACE, DEBUG, INFO, WARN, ERROR);
    });
    let records = output.records()?;
    assert_eq!(records.len(), 1);
    let record = &records[0];
    assert_eq!(record["severity_text"], text);
    assert_eq!(record["severity_number"], number);
    assert_eq!(record["scope"], "fixture::scope");
    assert_eq!(record["body"], "a line\nwith escapes");
    assert_eq!(record["resource"], json!({"service.name":"fixture", "service.version":"1.2.3", "process.pid":process::id()}));
    let attrs = &record["attributes"];
    assert_eq!((&attrs["signed"], &attrs["unsigned"], &attrs["ratio"], &attrs["enabled"], &attrs["label"]), (&json!(signed), &json!(unsigned), &json!(ratio), &json!(enabled), &json!(label)));
    assert_eq!((attrs["code.file.path"].is_string(), attrs["code.line.number"].is_number()), (located, located));
    assert_eq!((record.get("trace_id"), record.get("span_id"), record.get("trace_flags")), (None, None, None));
    let timestamp = record["timestamp"].as_str().ok_or(Location::caller())?;
    std::assert_matches!(timestamp.parse::<jiff::Timestamp>(), Ok(_));
    Ok(())
}

#[test]
fn attached_remote_context_correlates_event() -> Result<(), Failure> {
    let output = Arc::new(Capture::default());
    let remote = Context::new().with_remote_span_context(SpanContext::new(TraceId::from_bytes([0x21; 16]), SpanId::from_bytes([0x53; 8]), TraceFlags::SAMPLED, true, TraceState::default()));
    subscriber::with_default(tracing_subscriber::registry().with(output.layer()), || {
        let _guard = remote.attach();
        tracing::info!("remote operation");
    });
    let records = output.records()?;
    assert_eq!(records.iter().map(|record| (&record["trace_id"], &record["span_id"], &record["trace_flags"])).collect::<Vec<_>>(), vec![(
        &json!("21212121212121212121212121212121"),
        &json!("5353535353535353"),
        &json!("01")
    )]);
    Ok(())
}

#[test]
fn explicit_tracing_parent_correlates_event_without_entering_span() -> Result<(), Failure> {
    let output = Arc::new(Capture::default());
    let provider = SdkTracerProvider::builder().build();
    let (trace, span) = subscriber::with_default(
        tracing_subscriber::registry()
            .with(output.layer())
            .with(tracing_opentelemetry::layer().with_tracer(provider.tracer_with_scope(InstrumentationScope::builder("fixture").with_version(env!("CARGO_PKG_VERSION")).build()))),
        || {
            let parent = tracing::info_span!("operation");
            tracing::info!(parent: &parent, "explicit parent");
            let context = parent.context();
            let held = context.span();
            (held.span_context().trace_id().to_string(), held.span_context().span_id().to_string())
        },
    );
    let records = output.records()?;
    assert_eq!(records.iter().map(|record| (&record["trace_id"], &record["span_id"], &record["trace_flags"])).collect::<Vec<_>>(), vec![(&json!(trace), &json!(span), &json!("01"))]);
    Ok(())
}

#[test]
fn panic_event_uses_fatal_severity_without_replacing_explicit_location() -> Result<(), Failure> {
    let output = Arc::new(Capture::default());
    subscriber::with_default(tracing_subscriber::registry().with(output.layer()), || {
        tracing::error!(name: "panic", { {"code.file.path"} = "origin.rs", {"code.line.number"} = 47 }, "panicked");
    });
    let records = output.records()?;
    assert_eq!(records.iter().map(|record| (&record["severity_text"], &record["severity_number"], &record["body"], &record["attributes"])).collect::<Vec<_>>(), vec![(
        &json!("FATAL"),
        &json!(21),
        &json!("panicked"),
        &json!({"code.file.path":"origin.rs","code.line.number":47})
    )]);
    Ok(())
}

#[test]
fn forwarded_log_record_keeps_original_scope_and_attributes_without_bridge_fields() -> Result<(), Failure> {
    let output = Arc::new(Capture::default());
    subscriber::with_default(tracing_subscriber::registry().with(output.layer()), || {
        tracing_log::LogTracer::new().log(
            &log::Record::builder()
                .args(format_args!("forwarded warning"))
                .level(log::Level::Warn)
                .target("legacy::module")
                .module_path_static(Some(module_path!()))
                .file_static(Some(file!()))
                .line(Some(line!()))
                .build(),
        )
    });
    let records = output.records()?;
    assert_eq!(records.iter().map(|record| (&record["scope"], &record["severity_number"], &record["body"])).collect::<Vec<_>>(), vec![(
        &json!("legacy::module"),
        &json!(13),
        &json!("forwarded warning")
    )]);
    let attrs = records[0]["attributes"].as_object().ok_or(Location::caller())?;
    assert!(attrs.keys().all(|key| !key.starts_with("log.")), "bridge implementation fields leaked: {attrs:?}");
    assert_eq!(&attrs["code.file.path"], file!());
    Ok(())
}

#[test]
fn chained_error_records_outer_display_and_source_report() -> Result<(), Failure> {
    #[derive(Debug, thiserror::Error)]
    #[error("open transaction")]
    struct Outer(#[source] io::Error);
    let output = Arc::new(Capture::default());
    let error = Outer(io::Error::other("permission denied by peer"));
    subscriber::with_default(tracing_subscriber::registry().with(output.layer()), || {
        tracing::error!(error = &error as &dyn core::error::Error, "failed");
    });
    let records = output.records()?;
    let attrs = &records.first().ok_or(Location::caller())?["attributes"];
    assert_eq!(attrs["error"], "open transaction");
    let report = attrs["exception.stacktrace"].as_str().ok_or(Location::caller())?;
    assert!(report.contains("open transaction") && report.contains("permission denied by peer"), "error report lacked one of its causes: {report}");
    Ok(())
}
