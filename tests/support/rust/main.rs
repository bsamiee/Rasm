use core::assert_matches;
use core::fmt;
use std::io;
use std::path::Path;
use std::process::{ExitCode, Stdio};

use rasm_testing::{Scope, isolated, scoped, scoped_sync};
use rstest::rstest;
use tempfile::TempDir;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
enum PassOutcome {
    Unit,
    SuccessCode,
    OkResult,
}

#[derive(Debug, Clone, Copy)]
enum FailOutcome {
    ErrorResult,
    FailureCode,
    Panic,
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
enum Failure {
    #[error(transparent)]
    Io(#[from] io::Error),
    #[error(transparent)]
    Scope(#[from] Scope),
    #[error("body recorded no folder path")]
    MissingFolder,
    #[error("expected kept folder error, got {0}")]
    UnexpectedOutcome(String),
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn finish_pass(outcome: PassOutcome) -> ExitCode {
    match outcome {
        PassOutcome::Unit | PassOutcome::SuccessCode => ExitCode::SUCCESS,
        PassOutcome::OkResult => Ok::<(), fmt::Error>(()).map_or(ExitCode::FAILURE, |()| ExitCode::SUCCESS),
    }
}

fn finish_fail(outcome: FailOutcome) -> ExitCode {
    match outcome {
        FailOutcome::ErrorResult => Err::<(), _>(fmt::Error).map_or(ExitCode::FAILURE, |()| ExitCode::SUCCESS),
        FailOutcome::FailureCode => ExitCode::FAILURE,
        #[expect(clippy::panic, reason = "deliberately panics to verify scoped keeps the folder on unwind")]
        FailOutcome::Panic => panic!("intentional failure after writing fixture file"),
    }
}

#[rstest]
#[case::unit(PassOutcome::Unit)]
#[case::exit_success(PassOutcome::SuccessCode)]
#[case::ok_result(PassOutcome::OkResult)]
#[tokio::test]
async fn passed_async_body_removes_its_folder(#[case] outcome: PassOutcome) -> Result<(), Failure> {
    let parent = TempDir::new_in(env!("CARGO_TARGET_TMPDIR"))?;
    let mut seen = None;
    scoped(parent.path(), async |folder: &Path| -> Result<ExitCode, io::Error> {
        fs_err::tokio::write(folder.join("log"), "line").await?;
        seen = Some(folder.to_path_buf());
        Ok(finish_pass(outcome))
    })
    .await?;
    let folder = seen.ok_or(Failure::MissingFolder)?;
    assert_matches!(fs_err::tokio::metadata(&folder).await, Err(error) if error.kind() == io::ErrorKind::NotFound, "folder removed after pass: {}", folder.display());
    Ok(())
}

#[rstest]
#[case::unit(PassOutcome::Unit)]
#[case::exit_success(PassOutcome::SuccessCode)]
#[case::ok_result(PassOutcome::OkResult)]
fn passed_sync_body_removes_its_folder(#[case] outcome: PassOutcome) -> Result<(), Failure> {
    let parent = TempDir::new_in(env!("CARGO_TARGET_TMPDIR"))?;
    let mut seen = None;
    scoped_sync(parent.path(), |folder: &Path| -> Result<ExitCode, io::Error> {
        fs_err::write(folder.join("log"), "line")?;
        seen = Some(folder.to_path_buf());
        Ok(finish_pass(outcome))
    })?;
    let folder = seen.ok_or(Failure::MissingFolder)?;
    assert_matches!(fs_err::metadata(&folder), Err(error) if error.kind() == io::ErrorKind::NotFound, "folder removed after pass: {}", folder.display());
    Ok(())
}

#[rstest]
#[case::returned_err(FailOutcome::ErrorResult)]
#[case::exit_failure(FailOutcome::FailureCode)]
#[case::panicked(FailOutcome::Panic)]
#[tokio::test]
async fn failed_async_body_keeps_its_folder_with_its_files(#[case] outcome: FailOutcome) -> Result<(), Failure> {
    let parent = TempDir::new_in(env!("CARGO_TARGET_TMPDIR"))?;
    let mut seen = None;
    let result = scoped(parent.path(), async |folder: &Path| -> ExitCode {
        assert_matches!(fs_err::tokio::write(folder.join("log"), "line").await, Ok(()), "fixture write succeeds");
        seen = Some(folder.to_path_buf());
        finish_fail(outcome)
    })
    .await;
    let kept = match result {
        Err(Scope::Kept { kept }) => kept,
        other => return Err(Failure::UnexpectedOutcome(format!("{other:?}"))),
    };
    assert_eq!(Some(&kept), seen.as_ref(), "kept path matches body folder");
    assert_eq!(fs_err::tokio::read_to_string(kept.join("log")).await?, "line", "files remain in kept folder");
    Ok(())
}

#[rstest]
#[case::returned_err(FailOutcome::ErrorResult)]
#[case::exit_failure(FailOutcome::FailureCode)]
#[case::panicked(FailOutcome::Panic)]
fn failed_sync_body_keeps_its_folder_with_its_files(#[case] outcome: FailOutcome) -> Result<(), Failure> {
    let parent = TempDir::new_in(env!("CARGO_TARGET_TMPDIR"))?;
    let mut seen = None;
    let result = scoped_sync(parent.path(), |folder: &Path| -> ExitCode {
        assert_matches!(fs_err::write(folder.join("log"), "line"), Ok(()), "fixture write succeeds");
        seen = Some(folder.to_path_buf());
        finish_fail(outcome)
    });
    let kept = match result {
        Err(Scope::Kept { kept }) => kept,
        other => return Err(Failure::UnexpectedOutcome(format!("{other:?}"))),
    };
    assert_eq!(Some(&kept), seen.as_ref(), "kept path matches body folder");
    assert_eq!(fs_err::read_to_string(kept.join("log"))?, "line", "files remain in kept folder");
    Ok(())
}

#[tokio::test]
async fn async_folder_under_missing_parent_never_runs_body() -> Result<(), Failure> {
    let within = TempDir::new_in(env!("CARGO_TARGET_TMPDIR"))?;
    let missing = within.path().join("missing/parent");
    let mut ran = false;
    let outcome = scoped(&missing, async |_| ran = true).await;
    assert_matches!(outcome, Err(Scope::Folder(error)) if error.kind() == io::ErrorKind::NotFound, "missing parent is reported as io error");
    assert!(!ran, "body never runs when folder creation fails");
    Ok(())
}

#[test]
fn sync_folder_under_missing_parent_never_runs_body() -> Result<(), Failure> {
    let within = TempDir::new_in(env!("CARGO_TARGET_TMPDIR"))?;
    let missing = within.path().join("missing/parent");
    let mut ran = false;
    let outcome = scoped_sync(&missing, |_| ran = true);
    assert_matches!(outcome, Err(Scope::Folder(error)) if error.kind() == io::ErrorKind::NotFound, "missing parent is reported as io error");
    assert!(!ran, "body never runs when folder creation fails");
    Ok(())
}

#[cfg(unix)]
#[tokio::test]
async fn isolated_command_clears_host_environment_and_sets_folder_directories() -> Result<(), Failure> {
    scoped(Path::new(env!("CARGO_TARGET_TMPDIR")), async |folder: &Path| -> Result<(), io::Error> {
        let canonical = fs_err::tokio::canonicalize(folder).await?;
        let output = isolated("sh", &canonical)
            .args(["-c", r#"printf '%s\n%s\n%s\n%s\n%s\n' "$(pwd)" "$HOME" "$TMPDIR" "${CARGO_MANIFEST_DIR-UNSET}" "${PATH:+SET}""#])
            .stdin(Stdio::null())
            .output()
            .await?;
        assert!(output.status.success(), "sh exited cleanly: {}", String::from_utf8_lossy(&output.stderr));
        let text = String::from_utf8_lossy(&output.stdout);
        let lines = text.lines().collect::<Vec<_>>();
        let expected = canonical.display().to_string();
        assert_eq!(lines, [expected.as_str(), expected.as_str(), expected.as_str(), "UNSET", "SET"], "cwd, HOME, TMPDIR isolated; host env cleared; PATH preserved");
        Ok(())
    })
    .await?;
    Ok(())
}
