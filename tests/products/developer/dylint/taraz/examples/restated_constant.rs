use core::hint::black_box;
use std::env;

use opentelemetry::metrics::noop::NoopMeterProvider;
use opentelemetry::metrics::{Histogram, Meter, MeterProvider as _};
use opentelemetry::{Key, KeyValue};
use opentelemetry_otlp::OTEL_EXPORTER_OTLP_ENDPOINT;
use opentelemetry_semantic_conventions::attribute::{SERVICE_NAME, SERVICE_VERSION};
use serde::Deserialize;

// --- [VALUES] --------------------------------------------------------------------------

const ENDPOINT_LABEL: &str = "OTEL_EXPORTER_OTLP_ENDPOINT";

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Deserialize)]
struct Event {
    #[serde(rename = "service.name")]
    service: String,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn attribute() -> KeyValue { KeyValue::new("service.name", "service.namespace") } //~ restated_constant SERVICE_NAME

fn instrument(meter: &Meter) -> Histogram<f64> { meter.f64_histogram("http.server.request.duration").build() } //~ restated_constant HTTP_SERVER_REQUEST_DURATION

macro_rules! namespaced {
    () => {
        //~v restated_constant
        "service.namespace"
    };
}

const fn expanded() -> Key { Key::from_static_str(namespaced!()) }

fn labelled(key: &str) -> bool { matches!(key, "code.file.path") }

fn located(key: &Key, label: &str) -> bool {
    match key.as_str() {
        //~v restated_constant CODE_FILE_PATH
        "code.file.path" =>
            if let "service.version" = label {
                true
            } else {
                false
            },
        _ => false,
    }
}

const fn moved() -> (&'static str, &'static str) { ("mcp.method.name", "tools/list") }

const fn worded() -> (&'static str, &'static str) { ("request", "ping") }

const fn derived() -> [&'static str; 3] { [SERVICE_NAME, SERVICE_VERSION, OTEL_EXPORTER_OTLP_ENDPOINT] }

fn endpoint() -> Option<String> { env::var_os("OTEL_EXPORTER_OTLP_ENDPOINT").and_then(|value| value.into_string().ok()) } //~ restated_constant OTEL_EXPORTER_OTLP_ENDPOINT

const fn unloaded() -> &'static str { "OTEL_BSP_MAX_QUEUE_SIZE" }

fn decoded(event: Event) -> String { event.service }

// --- [ENTRY_POINTS] --------------------------------------------------------------------

fn main() {
    let outputs: [Option<u16>; 2] = [None, Some(128)]; //~ restated_constant infer the length
    let borrowed: &[Option<u16>; 2] = &[Some(256), None]; //~ restated_constant infer the length
    let repeated: [Option<u16>; 3] = [None; 3]; //~ restated_constant infer the length
    let inferred: [Option<u16>; 3] = [None; _];
    const WIDTH: usize = 3;
    let named: [Option<u16>; WIDTH] = [None; WIDTH];
    let selected: [Option<u16>; 4] = core::array::from_fn(|_| None);
    black_box((outputs, borrowed, repeated, inferred, named, selected));

    let meter = NoopMeterProvider::new().meter("fixture");
    black_box((ENDPOINT_LABEL, endpoint(), attribute(), instrument(&meter), located(&expanded(), "service.version"), labelled("code.file.path")));
    black_box((moved(), unloaded(), worded(), derived(), decoded));
}
