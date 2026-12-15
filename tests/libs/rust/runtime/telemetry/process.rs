use core::assert_matches;
use std::ffi::OsStr;
use std::path::Path;
use std::process::Output;

use clap::builder::{PossibleValuesParser, TypedValueParser as _};
use clap::{Arg, Command};
use rasm_telemetry::process::{Lenient, Options};
use rstest::rstest;
use serde_json::Value;
use wiremock::matchers::{method, path};
use wiremock::{Mock, MockServer, ResponseTemplate};

use crate::{Failure, Missing, directory};

// --- [OPERATIONS] ----------------------------------------------------------------------

fn decode(output: &Output) -> serde_json::Result<Vec<Value>> { output.stderr.split(|&byte| byte == b'\n').filter(|line| !line.is_empty()).map(serde_json::from_slice).collect() }

#[rstest]
#[case::empty("", None)]
#[case::valid("trace", Some("trace"))]
fn lenient_parser_distinguishes_absence_and_valid_value(#[case] text: &str, #[case] want: Option<&str>) -> Result<(), Failure> {
    let mut command = Command::new("fixture").arg(Arg::new("level").long("level"));
    command.build();
    let arg = command.get_arguments().find(|arg| arg.get_id() == "level").ok_or(Failure::Missing(Missing::LevelArgument))?;
    let parser = Lenient(PossibleValuesParser::new(["debug", "trace"]));
    assert_matches!(parser.parse_ref(&command, Some(arg), OsStr::new(text))?, Ok(value) if value.as_deref() == want, "input {text:?}");
    Ok(())
}

#[rstest]
#[case::sdk("OTEL_SERVICE_NAME", true)]
#[case::carrier("TRACEPARENT", false)]
#[case::embedded_prefix("NOT_OTEL_SERVICE_NAME", false)]
fn only_sdk_prefixed_variables_are_exported(#[case] variable: &str, #[case] want: bool) {
    assert_eq!(Options::exported(variable), want);
}

#[tokio::test]
async fn fixture_reports_refused_env_and_reloads_only_unfixed_scope() -> Result<(), Failure> {
    let directory = directory()?;
    let output = rasm_testing::isolated(env!("CARGO_BIN_EXE_telemetry-fixture"), directory.path()).args(["--log-target", "stderr"]).env("OTEL_TRACES_EXPORTER", "unknown").output().await?;
    assert!(output.status.success(), "fixture status {}; stderr {}", output.status, String::from_utf8_lossy(&output.stderr));
    let records = decode(&output)?;
    assert_eq!(records.iter().filter_map(|record| record["body"].as_str()).collect::<Vec<_>>(), vec![
        "setting ignored, default stands",
        "visible before reload",
        "external warning",
        "fixed error",
        "visible after reload",
        "reported filter",
        "inside request"
    ]);
    assert_eq!(records[0]["attributes"]["setting"], "OTEL_TRACES_EXPORTER");
    assert_eq!(records[0]["attributes"]["value"], "unknown");
    assert_eq!(records[5]["attributes"]["level"], "debug");
    assert_eq!(records[1]["resource"]["service.name"], "telemetry-fixture");
    Ok(())
}

#[tokio::test]
async fn file_target_flushes_ndjson_and_mirrors_only_warning_text_to_stderr() -> Result<(), Failure> {
    let dir = directory()?;
    let output = rasm_testing::isolated(env!("CARGO_BIN_EXE_telemetry-fixture"), dir.path()).arg("--folder").arg(dir.path()).output().await?;
    assert!(output.status.success(), "fixture status {}; stderr {}", output.status, String::from_utf8_lossy(&output.stderr));
    let file = fs_err::tokio::read_to_string(dir.path().join("telemetry-fixture.log")).await?;
    let records = file.lines().map(serde_json::from_str::<Value>).collect::<Result<Vec<_>, _>>()?;
    assert_eq!(records.iter().filter_map(|record| record["body"].as_str()).collect::<Vec<_>>(), vec![
        "visible before reload",
        "external warning",
        "fixed error",
        "visible after reload",
        "reported filter",
        "inside request"
    ]);
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert_eq!(stderr.lines().count(), 2, "unexpected stderr {stderr}");
    assert!(stderr.contains("external warning") && stderr.contains("fixed error"), "expected both warning and error in stderr {stderr}");
    Ok(())
}

#[tokio::test]
async fn fixture_exports_trace_and_logs_over_otlp_http_json_with_remote_parent() -> Result<(), Failure> {
    let server = MockServer::start().await;
    Mock::given(method("POST")).and(path("/v1/traces")).respond_with(ResponseTemplate::new(200).set_body_json(serde_json::json!({}))).expect(1).mount(&server).await;
    Mock::given(method("POST")).and(path("/v1/logs")).respond_with(ResponseTemplate::new(200).set_body_json(serde_json::json!({}))).expect(1).mount(&server).await;
    let dir = directory()?;
    let output = rasm_testing::isolated(env!("CARGO_BIN_EXE_telemetry-fixture"), dir.path())
        .args(["--log-target", "stderr"])
        .env("OTEL_TRACES_EXPORTER", "otlp")
        .env("OTEL_LOGS_EXPORTER", "otlp")
        .env("OTEL_EXPORTER_OTLP_PROTOCOL", "http/json")
        .env("OTEL_EXPORTER_OTLP_ENDPOINT", server.uri())
        .env("OTEL_SERVICE_NAME", "otlp-fixture")
        .env("TRACEPARENT", "00-0123456789abcdef0123456789abcdef-fedcba9876543210-01")
        .output()
        .await?;
    assert!(output.status.success(), "fixture status {}; stderr {}", output.status, String::from_utf8_lossy(&output.stderr));
    let received = server.received_requests().await.ok_or(Failure::Missing(Missing::OtlpRequests))?;
    let traces = received.iter().find(|request| request.url.path() == "/v1/traces").ok_or(Failure::Missing(Missing::OtlpTraceRequest))?;
    let trace: Value = serde_json::from_slice(&traces.body)?;
    let span = &trace["resourceSpans"][0]["scopeSpans"][0]["spans"][0];
    assert_eq!(
        (&span["name"], &span["traceId"], &span["parentSpanId"]),
        (&serde_json::json!("request"), &serde_json::json!("0123456789abcdef0123456789abcdef"), &serde_json::json!("fedcba9876543210"))
    );
    let log_request = received.iter().find(|request| request.url.path() == "/v1/logs").ok_or(Failure::Missing(Missing::OtlpLogRequest))?;
    let records: Value = serde_json::from_slice(&log_request.body)?;
    let request = records["resourceLogs"]
        .as_array()
        .ok_or(Failure::Missing(Missing::ResourceLogs))?
        .iter()
        .filter_map(|resource| resource["scopeLogs"].as_array())
        .flatten()
        .filter_map(|scope| scope["logRecords"].as_array())
        .flatten()
        .find(|log| log["body"]["stringValue"] == "inside request")
        .ok_or(Failure::Missing(Missing::CorrelatedLog))?;
    assert_eq!((&request["traceId"], &request["spanId"]), (&span["traceId"], &span["spanId"]));
    Ok(())
}

#[test]
fn lenient_parser_preserves_completion_values_of_underlying_parser() -> Result<(), Failure> {
    let parser = Lenient(PossibleValuesParser::new(["trace", "debug"]));
    let values = parser.possible_values().ok_or(Failure::Missing(Missing::PossibleCompletionValues))?;
    assert_eq!(values.map(|value| value.get_name().to_owned()).collect::<Vec<_>>(), vec!["trace", "debug"]);
    Ok(())
}

#[tokio::test]
async fn missing_file_target_directory_is_reported_and_work_does_not_run() -> Result<(), Failure> {
    let dir = directory()?;
    let output = rasm_testing::isolated(env!("CARGO_BIN_EXE_telemetry-fixture"), dir.path()).output().await?;
    assert!(!output.status.success(), "file target unexpectedly started without a log directory");
    let records = decode(&output)?;
    assert_eq!(records.iter().filter_map(|record| record["body"].as_str()).collect::<Vec<_>>(), vec!["command failed"]);
    assert_eq!(records[0]["attributes"]["exception.message"], "log target `file` has no folder, pass a log folder");
    Ok(())
}

#[tokio::test]
async fn installed_panic_hook_exports_real_panic_as_fatal_with_location_and_stacktrace() -> Result<(), Failure> {
    let dir = directory()?;
    let output = rasm_testing::isolated(env!("CARGO_BIN_EXE_telemetry-fixture"), dir.path()).args(["--log-target", "stderr", "--panic-after-start"]).output().await?;
    assert!(!output.status.success(), "a panicking fixture exited successfully");
    let records = output.stderr.split(|&byte| byte == b'\n').filter(|line| line.starts_with(b"{")).map(serde_json::from_slice::<Value>).collect::<Result<Vec<_>, _>>()?;
    let fatal = records.iter().find(|record| record["severity_number"] == 21).ok_or(Failure::Missing(Missing::FatalPanicRecord))?;
    assert_eq!(
        (&fatal["severity_text"], &fatal["body"], &fatal["attributes"]["exception.message"]),
        (&serde_json::json!("FATAL"), &serde_json::json!("panicked"), &serde_json::json!("fixture panic"))
    );
    let attrs = &fatal["attributes"];
    let stacktrace = attrs["exception.stacktrace"].as_str().ok_or(Failure::Missing(Missing::PanicStacktrace))?;
    assert!(stacktrace.contains("telemetry_fixture"), "panic stacktrace missing the panicking program: {stacktrace}");
    let source = attrs["code.file.path"].as_str().ok_or(Failure::Missing(Missing::PanicSourceFile))?;
    assert!(Path::new(source).ends_with("telemetry/fixture.rs"), "wrong panic source: {source}");
    assert!(attrs["code.line.number"].as_u64().is_some_and(|line| line > 0), "panic location missing a valid line number");
    Ok(())
}
