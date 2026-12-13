use core::time::Duration;
use std::io;
use std::process::Output;
#[cfg(unix)]
use std::process::Stdio;

use rasm_testing::isolated;
use rstest::rstest;
use serde_json::{Value, json};
use tempfile::TempDir;
#[cfg(unix)]
use tokio::io::{AsyncBufReadExt as _, BufReader};
use tokio::process::Command;
use tokio::time::error::Elapsed;
use tokio::time::timeout;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
enum Missing {
    Settings,
    Export,
    Stdout,
    Ready,
    Pid,
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
enum Failure {
    #[error(transparent)]
    Io(#[from] io::Error),
    #[error(transparent)]
    Timeout(#[from] Elapsed),
    #[error(transparent)]
    Json(#[from] serde_json::Error),
    #[error(transparent)]
    Utf8(#[from] core::str::Utf8Error),
    #[error("fixture {0:?} missing")]
    Missing(Missing),
    #[error("fixture failed: {0:?}")]
    Exited(Output),
    #[cfg(unix)]
    #[error(transparent)]
    Signal(#[from] nix::errno::Errno),
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn command(folder: &TempDir) -> Command {
    let mut command = isolated(env!("CARGO_BIN_EXE_cli-fixture"), folder.path());
    command.env("CLI_FIXTURE_LOG_TARGET", "stderr");
    command
}

async fn invoked(command: &mut Command) -> Result<Value, Failure> {
    let output = timeout(Duration::from_secs(10), command.output()).await??;
    let decoded =
        serde_path_to_error::deserialize(&mut serde_json::Deserializer::from_slice(&output.stdout))
            .map_err(serde_path_to_error::Error::into_inner);
    output
        .status
        .success()
        .ok_or(Failure::Exited(output))
        .and_then(|()| decoded.map_err(Failure::from))
}

#[tokio::test]
async fn missing_required_argument_is_usage_error() -> Result<(), Failure> {
    let folder = TempDir::new_in(env!("CARGO_TARGET_TMPDIR"))?;
    let output = timeout(Duration::from_secs(10), command(&folder).output()).await??;
    assert_eq!(output.status.code(), Some(64));
    let diagnostic = core::str::from_utf8(&output.stderr)?;
    assert!(diagnostic.contains("--required <REQUIRED>"), "{diagnostic}");
    assert_eq!(output.stdout, b"");
    Ok(())
}

#[tokio::test]
async fn help_and_manual_work_without_required_arguments() -> Result<(), Failure> {
    let folder = TempDir::new_in(env!("CARGO_TARGET_TMPDIR"))?;
    let output = timeout(
        Duration::from_secs(10),
        command(&folder).arg("--help").output(),
    )
    .await??;
    assert_eq!(output.status.code(), Some(0));
    let help = core::str::from_utf8(&output.stdout)?;
    assert!(
        help.contains("Report effective CLI invocation and observe shutdown signals."),
        "{help}"
    );
    assert!(help.contains("--required <REQUIRED>"), "{help}");
    assert!(help.contains("--manual <DIRECTORY>"), "{help}");
    let manual = folder.path().join("man");
    let generated = timeout(
        Duration::from_secs(10),
        command(&folder).arg("--manual").arg(&manual).output(),
    )
    .await??;
    assert_eq!(generated.status.code(), Some(0), "{generated:?}");
    let printed = fs_err::tokio::read_to_string(manual.join("cli-fixture.1")).await?;
    assert!(
        printed.lines().any(|line| line.starts_with(".TH ")
            && (line.contains("cli-fixture") || line.contains("cli\\-fixture"))),
        "{printed}"
    );
    assert!(
        printed.contains("Report effective CLI invocation"),
        "{printed}"
    );
    Ok(())
}

#[tokio::test]
async fn completion_registers_the_program_without_invoking_work() -> Result<(), Failure> {
    let folder = TempDir::new_in(env!("CARGO_TARGET_TMPDIR"))?;
    let output = timeout(
        Duration::from_secs(10),
        command(&folder).env("COMPLETE", "bash").output(),
    )
    .await??;
    assert_eq!(output.status.code(), Some(0));
    let script = core::str::from_utf8(&output.stdout)?;
    assert!(
        script.contains("complete ") && script.contains("cli-fixture"),
        "{script}"
    );
    assert_eq!(output.stderr, b"");
    Ok(())
}

#[tokio::test]
async fn prefixed_settings_override_unqualified_environment() -> Result<(), Failure> {
    let folder = TempDir::new_in(env!("CARGO_TARGET_TMPDIR"))?;
    let actual = invoked(
        command(&folder)
            .args(["--required", "go"])
            .env("SETTINGS", "wrong.toml")
            .env("CLI_FIXTURE_SETTINGS", "right.toml")
            .env("CLI_FIXTURE_TAG", "from-env"),
    )
    .await?;
    assert_eq!(actual["layers"], json!(["right.toml"]));
    assert_eq!(actual["tags"], json!(["from-env"]));
    Ok(())
}

#[tokio::test]
async fn settings_keep_every_explicit_value() -> Result<(), Failure> {
    let folder = TempDir::new_in(env!("CARGO_TARGET_TMPDIR"))?;
    let actual =
        invoked(command(&folder).args(["--required", "go", "--tag", "first", "--tag", "second"]))
            .await?;
    assert_eq!(actual["tags"], json!(["first", "second"]));
    let rows = actual["settings"]
        .as_array()
        .ok_or(Failure::Missing(Missing::Settings))?;
    assert_eq!(
        rows.iter()
            .filter(|row| row[0] == "CLI_FIXTURE_TAG")
            .collect::<Vec<_>>(),
        [
            &json!(["CLI_FIXTURE_TAG", "first"]),
            &json!(["CLI_FIXTURE_TAG", "second"])
        ]
    );
    Ok(())
}

#[rstest]
#[case::disabled("none")]
#[case::trace_only("tracecontext")]
#[case::both("tracecontext,baggage")]
#[tokio::test]
async fn propagation_headers_are_never_exported_to_child_environment(
    #[case] propagators: &str,
) -> Result<(), Failure> {
    let folder = TempDir::new_in(env!("CARGO_TARGET_TMPDIR"))?;
    let actual = invoked(
        command(&folder)
            .args(["--required", "go"])
            .env("OTEL_PROPAGATORS", propagators)
            .env("OTEL_SERVICE_NAME", "external")
            .env(
                "TRACEPARENT",
                "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01",
            )
            .env("TRACESTATE", "vendor=value")
            .env("BAGGAGE", "shop=book"),
    )
    .await?;
    let rows = actual["export"]
        .as_array()
        .ok_or(Failure::Missing(Missing::Export))?;
    let pairs = rows
        .iter()
        .map(Value::to_string)
        .collect::<std::collections::BTreeSet<_>>();
    assert_eq!(
        pairs,
        [
            json!(["OTEL_SERVICE_NAME", "external"]),
            json!(["OTEL_PROPAGATORS", propagators])
        ]
        .iter()
        .map(Value::to_string)
        .collect()
    );
    let settings = actual["settings"]
        .as_array()
        .ok_or(Failure::Missing(Missing::Settings))?;
    assert_eq!(settings, &[json!(["CLI_FIXTURE_LOG_TARGET", "stderr"])]);
    Ok(())
}

#[tokio::test]
async fn explicit_folder_roots_are_resolved_by_artifact_kind() -> Result<(), Failure> {
    let folder = TempDir::new_in(env!("CARGO_TARGET_TMPDIR"))?;
    let actual = invoked(command(&folder).args([
        "--required",
        "go",
        "--output-dir",
        "out",
        "--cache-dir",
        "cache",
        "--state-dir",
        "state",
        "--runtime-dir",
        "run",
    ]))
    .await?;
    let output = camino::Utf8Path::new("out");
    assert_eq!(
        [
            &actual["log"],
            &actual["image"],
            &actual["cache"],
            &actual["state"],
            &actual["runtime"]
        ],
        [
            &json!(output.join("log")),
            &json!(output.join("image")),
            &json!("cache"),
            &json!("state"),
            &json!("run")
        ]
    );
    Ok(())
}

#[cfg(unix)]
#[rstest]
#[case::terminate(nix::sys::signal::Signal::SIGTERM)]
#[case::interrupt(nix::sys::signal::Signal::SIGINT)]
#[case::hangup(nix::sys::signal::Signal::SIGHUP)]
#[tokio::test]
async fn registered_signals_reach_work(
    #[case] signal: nix::sys::signal::Signal,
) -> Result<(), Failure> {
    let folder = TempDir::new_in(env!("CARGO_TARGET_TMPDIR"))?;
    let mut child = command(&folder)
        .args(["--required", "go", "--wait"])
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()?;
    let mut lines = BufReader::new(
        child
            .stdout
            .take()
            .ok_or(Failure::Missing(Missing::Stdout))?,
    )
    .lines();
    let ready = timeout(Duration::from_secs(10), lines.next_line())
        .await??
        .ok_or(Failure::Missing(Missing::Ready))?;
    let actual: Value =
        serde_path_to_error::deserialize(&mut serde_json::Deserializer::from_str(&ready))
            .map_err(serde_path_to_error::Error::into_inner)?;
    assert_eq!(actual["required"], "go");
    let pid = child
        .id()
        .and_then(|id| i32::try_from(id).ok())
        .ok_or(Failure::Missing(Missing::Pid))?;
    nix::sys::signal::kill(nix::unistd::Pid::from_raw(pid), signal)?;
    assert_eq!(
        timeout(Duration::from_secs(10), lines.next_line())
            .await??
            .as_deref(),
        Some("shutdown")
    );
    assert_eq!(
        timeout(Duration::from_secs(10), child.wait())
            .await??
            .code(),
        Some(0)
    );
    Ok(())
}
