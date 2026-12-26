#[cfg(unix)]
use core::panic::Location;
use core::time::Duration;
use std::collections::BTreeSet;
use std::io;
use std::process::Output;
#[cfg(unix)]
use std::process::Stdio;

use camino::Utf8PathBuf;
use rasm_cli_tests::invocation::Report;
use rasm_testing::process::isolated;
#[cfg(unix)]
use rasm_testing::process::signal;
use rstest::rstest;
use tempfile::TempDir;
#[cfg(unix)]
use tokio::io::{AsyncBufReadExt as _, BufReader};
use tokio::process::Command;
use tokio::time::timeout;

use crate::errors::Failure;
use crate::json;

// --- [OPERATIONS] ----------------------------------------------------------------------

async fn invoked(command: &mut Command) -> Result<Report, Failure> {
    match timeout(PATIENCE, command.output()).await?? {
        Output { status, stdout, .. } if status.success() => json::read(&stdout),
        refused => Err(Failure::Exited(refused)),
    }
}

// --- [FIXTURES] ------------------------------------------------------------------------

const PATIENCE: Duration = Duration::from_secs(10);

fn command(folder: &TempDir) -> io::Result<Command> {
    let mut command = isolated(env!("CARGO_BIN_EXE_cli-fixture"), folder.path())?;
    command.env("CLI_FIXTURE_LOG_TARGET", "stderr");
    Ok(command)
}

// --- [TESTS] ---------------------------------------------------------------------------

// --- [ARGUMENTS]

#[tokio::test]
async fn missing_required_argument_is_usage_error() -> Result<(), Failure> {
    let folder = TempDir::new_in(env!("CARGO_TARGET_TMPDIR"))?;
    let output = timeout(PATIENCE, command(&folder)?.output()).await??;
    assert_eq!(output.status.code(), Some(64));
    let diagnostic = core::str::from_utf8(&output.stderr)?;
    assert!(diagnostic.contains("--required <REQUIRED>"), "{diagnostic}");
    assert_eq!(output.stdout, b"");
    Ok(())
}

#[tokio::test]
async fn help_and_manual_work_without_required_arguments() -> Result<(), Failure> {
    let folder = TempDir::new_in(env!("CARGO_TARGET_TMPDIR"))?;
    let output = timeout(PATIENCE, command(&folder)?.arg("--help").output()).await??;
    assert_eq!(output.status.code(), Some(0));
    let help = core::str::from_utf8(&output.stdout)?;
    assert!(help.contains("Report effective CLI invocation and observe shutdown signals."), "{help}");
    assert!(help.contains("--required <REQUIRED>"), "{help}");
    assert!(help.contains("--manual <DIRECTORY>"), "{help}");
    let manual = folder.path().join("man");
    let generated = timeout(PATIENCE, command(&folder)?.arg("--manual").arg(&manual).output()).await??;
    assert_eq!(generated.status.code(), Some(0), "{generated:?}");
    let printed = fs_err::tokio::read_to_string(manual.join("cli-fixture.1")).await?;
    assert!(printed.lines().any(|line| line.starts_with(".TH ") && (line.contains("cli-fixture") || line.contains("cli\\-fixture"))), "{printed}");
    assert!(printed.contains("Report effective CLI invocation"), "{printed}");
    Ok(())
}

#[tokio::test]
async fn completion_registers_the_program_without_invoking_work() -> Result<(), Failure> {
    let folder = TempDir::new_in(env!("CARGO_TARGET_TMPDIR"))?;
    let output = timeout(PATIENCE, command(&folder)?.env("COMPLETE", "bash").output()).await??;
    assert_eq!(output.status.code(), Some(0));
    let script = core::str::from_utf8(&output.stdout)?;
    assert!(script.contains("complete ") && script.contains("cli-fixture"), "{script}");
    assert_eq!(output.stderr, b"");
    Ok(())
}

// --- [INVOCATION]

#[tokio::test]
async fn prefixed_settings_override_unqualified_environment() -> Result<(), Failure> {
    let folder = TempDir::new_in(env!("CARGO_TARGET_TMPDIR"))?;
    let actual = invoked(command(&folder)?.args(["--required", "go"]).env("SETTINGS", "wrong.toml").env("CLI_FIXTURE_SETTINGS", "right.toml").env("CLI_FIXTURE_TAG", "from-env")).await?;
    assert_eq!((actual.layers, actual.tags), (vec![Utf8PathBuf::from("right.toml")], vec!["from-env".to_owned()]));
    Ok(())
}

#[tokio::test]
async fn settings_keep_every_explicit_value() -> Result<(), Failure> {
    let folder = TempDir::new_in(env!("CARGO_TARGET_TMPDIR"))?;
    let actual = invoked(command(&folder)?.args(["--required", "go", "--tag", "first", "--tag", "second"])).await?;
    assert_eq!(actual.tags, ["first", "second"]);
    let values = actual.settings.iter().filter(|(name, _)| name.as_deref() == Some("CLI_FIXTURE_TAG")).map(|(_, value)| value.as_deref()).collect::<Vec<_>>();
    assert_eq!(values, [Some("first"), Some("second")]);
    Ok(())
}

#[rstest]
#[case::disabled("none")]
#[case::trace_only("tracecontext")]
#[case::both("tracecontext,baggage")]
#[tokio::test]
async fn propagation_headers_are_never_exported_to_child_environment(#[case] propagators: &str) -> Result<(), Failure> {
    let folder = TempDir::new_in(env!("CARGO_TARGET_TMPDIR"))?;
    let actual = invoked(
        command(&folder)?
            .args(["--required", "go"])
            .env("OTEL_PROPAGATORS", propagators)
            .env("OTEL_SERVICE_NAME", "external")
            .env("TRACEPARENT", "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01")
            .env("TRACESTATE", "vendor=value")
            .env("BAGGAGE", "shop=book"),
    )
    .await?;
    let pairs = actual.export.iter().map(|(name, value)| (name.as_deref(), value.as_deref())).collect::<BTreeSet<_>>();
    assert_eq!(pairs, BTreeSet::from([(Some("OTEL_SERVICE_NAME"), Some("external")), (Some("OTEL_PROPAGATORS"), Some(propagators))]));
    assert_eq!(actual.settings, [(Some("CLI_FIXTURE_LOG_TARGET".to_owned()), Some("stderr".to_owned()))]);
    Ok(())
}

#[tokio::test]
async fn explicit_folder_roots_are_resolved_by_artifact_kind() -> Result<(), Failure> {
    let folder = TempDir::new_in(env!("CARGO_TARGET_TMPDIR"))?;
    let actual = invoked(command(&folder)?.args(["--required", "go", "--output-dir", "out", "--cache-dir", "cache", "--state-dir", "state", "--runtime-dir", "run"])).await?;
    assert_eq!([actual.log, actual.image, actual.cache, actual.state, actual.runtime], ["out/log", "out/image", "cache", "state", "run"].map(|path| Some(Utf8PathBuf::from(path))));
    Ok(())
}

// --- [SHUTDOWN]

#[cfg(unix)]
#[rstest]
#[case::terminate(nix::sys::signal::Signal::SIGTERM)]
#[case::interrupt(nix::sys::signal::Signal::SIGINT)]
#[case::hangup(nix::sys::signal::Signal::SIGHUP)]
#[tokio::test]
async fn registered_signals_reach_work(#[case] kind: nix::sys::signal::Signal) -> Result<(), Failure> {
    let folder = TempDir::new_in(env!("CARGO_TARGET_TMPDIR"))?;
    let mut child = command(&folder)?.args(["--required", "go", "--wait"]).stdout(Stdio::piped()).stderr(Stdio::piped()).spawn()?;
    let mut lines = BufReader::new(child.stdout.take().ok_or(Location::caller())?).lines();
    let ready = timeout(PATIENCE, lines.next_line()).await??.ok_or(Location::caller())?;
    let actual: Report = json::read(ready.as_bytes())?;
    assert_eq!(actual.required, "go");
    signal(child.id().ok_or(Location::caller())?, kind)?;
    assert_eq!(timeout(PATIENCE, lines.next_line()).await??.as_deref(), Some("shutdown"));
    assert_eq!(timeout(PATIENCE, child.wait()).await??.code(), Some(0));
    Ok(())
}
