use core::assert_matches;
use std::io;
use std::path::Path;
use std::process::ExitCode;
#[cfg(unix)]
use std::process::Stdio;

#[cfg(unix)]
use rasm_testing::isolated;
use rasm_testing::{Scope, scoped, scoped_sync};
use rstest::rstest;
use tempfile::TempDir;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
enum FailOutcome {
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
    #[error("expected kept folder error, got success")]
    UnexpectedSuccess,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn finish_fail(outcome: FailOutcome) -> ExitCode {
    match outcome {
        FailOutcome::FailureCode => ExitCode::FAILURE,
        #[expect(clippy::panic, reason = "deliberately panics to verify scoped keeps the folder on unwind")]
        FailOutcome::Panic => panic!("intentional failure after writing fixture file"),
    }
}

#[tokio::test]
async fn passed_async_body_removes_its_folder() -> Result<(), Failure> {
    let parent = TempDir::new_in(env!("CARGO_TARGET_TMPDIR"))?;
    scoped(parent.path(), async |folder: &Path| fs_err::tokio::write(folder.join("log"), "line").await).await?;
    assert_matches!(fs_err::tokio::read_dir(parent.path()).await?.next_entry().await?, None, "folder removed after pass");
    Ok(())
}

#[test]
fn passed_sync_body_removes_its_folder() -> Result<(), Failure> {
    let parent = TempDir::new_in(env!("CARGO_TARGET_TMPDIR"))?;
    scoped_sync(parent.path(), |folder: &Path| fs_err::write(folder.join("log"), "line"))?;
    assert_matches!(fs_err::read_dir(parent.path())?.next(), None, "folder removed after pass");
    Ok(())
}

#[rstest]
#[case::exit_failure(FailOutcome::FailureCode)]
#[case::panicked(FailOutcome::Panic)]
#[tokio::test]
async fn failed_async_body_keeps_its_folder_with_its_files(#[case] outcome: FailOutcome) -> Result<(), Failure> {
    let parent = TempDir::new_in(env!("CARGO_TARGET_TMPDIR"))?;
    let kept = match scoped(parent.path(), async |folder: &Path| fs_err::tokio::write(folder.join("log"), "line").await.map(|()| finish_fail(outcome))).await {
        Err(Scope::Kept { kept }) => Ok(kept),
        Err(error @ Scope::Folder(_)) => Err(Failure::from(error)),
        Ok(()) => Err(Failure::UnexpectedSuccess),
    }?;
    assert_eq!(kept.parent(), Some(parent.path()), "kept folder is the body folder");
    assert_eq!(fs_err::tokio::read_to_string(kept.join("log")).await?, "line", "files remain in kept folder");
    Ok(())
}

#[rstest]
#[case::exit_failure(FailOutcome::FailureCode)]
#[case::panicked(FailOutcome::Panic)]
fn failed_sync_body_keeps_its_folder_with_its_files(#[case] outcome: FailOutcome) -> Result<(), Failure> {
    let parent = TempDir::new_in(env!("CARGO_TARGET_TMPDIR"))?;
    let kept = match scoped_sync(parent.path(), |folder: &Path| fs_err::write(folder.join("log"), "line").map(|()| finish_fail(outcome))) {
        Err(Scope::Kept { kept }) => Ok(kept),
        Err(error @ Scope::Folder(_)) => Err(Failure::from(error)),
        Ok(()) => Err(Failure::UnexpectedSuccess),
    }?;
    assert_eq!(kept.parent(), Some(parent.path()), "kept folder is the body folder");
    assert_eq!(fs_err::read_to_string(kept.join("log"))?, "line", "files remain in kept folder");
    Ok(())
}

#[tokio::test]
async fn async_folder_under_missing_parent_never_runs_body() -> Result<(), Failure> {
    let within = TempDir::new_in(env!("CARGO_TARGET_TMPDIR"))?;
    assert_matches!(scoped(&within.path().join("missing/parent"), async |_| ExitCode::FAILURE).await, Err(Scope::Folder(error)) if error.kind() == io::ErrorKind::NotFound, "missing parent is reported as io error, never as the kept folder a run body would leave");
    Ok(())
}

#[test]
fn sync_folder_under_missing_parent_never_runs_body() -> Result<(), Failure> {
    let within = TempDir::new_in(env!("CARGO_TARGET_TMPDIR"))?;
    assert_matches!(scoped_sync(&within.path().join("missing/parent"), |_| ExitCode::FAILURE), Err(Scope::Folder(error)) if error.kind() == io::ErrorKind::NotFound, "missing parent is reported as io error, never as the kept folder a run body would leave");
    Ok(())
}

#[cfg(unix)]
#[tokio::test]
async fn isolated_command_clears_host_environment_and_sets_folder_directories() -> Result<(), Failure> {
    scoped(Path::new(env!("CARGO_TARGET_TMPDIR")), async |folder: &Path| -> Result<(), io::Error> {
        let canonical = fs_err::tokio::canonicalize(folder).await?;
        let output = isolated("sh", &canonical).args(["-c", r#"printf '%s\n' "$(pwd)" "$HOME" "$TMPDIR" "${CARGO_MANIFEST_DIR-UNSET}" "${PATH:+SET}""#]).stdin(Stdio::null()).output().await?;
        assert!(output.status.success(), "sh exited cleanly: {}", String::from_utf8_lossy(&output.stderr));
        assert_eq!(String::from_utf8_lossy(&output.stdout), format!("{dir}\n{dir}\n{dir}\nUNSET\nSET\n", dir = canonical.display()), "cwd, HOME, TMPDIR isolated; host env cleared; PATH preserved");
        Ok(())
    })
    .await
    .map_err(Failure::from)
}
