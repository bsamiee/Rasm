use core::assert_matches;
use core::cell::Cell;
use std::io;
use std::path::{Path, PathBuf};
use std::process::ExitCode;
#[cfg(unix)]
use std::process::Stdio;

#[cfg(unix)]
use rasm_testing::isolated;
use rasm_testing::{Scope, scoped, scoped_sync};
use rstest::{fixture, rstest};
use tempfile::TempDir;

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, derive_more::Display, derive_more::Error, derive_more::From)]
enum Failure {
    Io(io::Error),
    Scope(Scope),
    #[display("expected kept folder error, got success")]
    UnexpectedSuccess,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

#[fixture]
fn parent() -> io::Result<TempDir> {
    let target = Path::new(env!("CARGO_TARGET_TMPDIR"));
    TempDir::new_in(target)
}

#[expect(clippy::panic, reason = "deliberately panics to verify scoped keeps the folder on unwind")]
fn unwind() -> ExitCode { panic!("intentional failure after writing fixture file") }

#[track_caller]
fn kept_folder(parent: &Path, result: Result<(), Scope>) -> Result<PathBuf, Failure> {
    let kept = match result.err().ok_or(Failure::UnexpectedSuccess)? {
        Scope::Kept { kept } => Ok(kept),
        error @ Scope::Folder(_) => Err(error),
    }?;
    assert_eq!(kept.parent(), Some(parent), "kept folder is under the fixture parent");
    Ok(kept)
}

#[rstest]
#[tokio::test]
async fn passed_async_body_removes_its_folder(parent: io::Result<TempDir>) -> Result<(), Failure> {
    let parent = parent?;
    scoped(parent.path(), async |folder: &Path| fs_err::tokio::write(folder.join("log"), "line").await).await?;
    assert_matches!(fs_err::tokio::read_dir(parent.path()).await?.next_entry().await?, None, "folder removed after pass");
    Ok(())
}

#[rstest]
fn passed_sync_body_removes_its_folder(parent: io::Result<TempDir>) -> Result<(), Failure> {
    let parent = parent?;
    scoped_sync(parent.path(), |folder: &Path| fs_err::write(folder.join("log"), "line"))?;
    assert_matches!(fs_err::read_dir(parent.path())?.next().transpose()?, None, "folder removed after pass");
    Ok(())
}

#[rstest]
#[case::exit_failure(|| ExitCode::FAILURE)]
#[case::panicked(unwind)]
#[tokio::test]
async fn failed_async_body_keeps_its_folder_with_its_files(parent: io::Result<TempDir>, #[case] outcome: fn() -> ExitCode) -> Result<(), Failure> {
    let parent = parent?;
    let result = scoped(parent.path(), async |folder: &Path| fs_err::tokio::write(folder.join("log"), "line").await.map(|()| outcome())).await;
    let kept = kept_folder(parent.path(), result)?;
    assert_eq!(fs_err::tokio::read_to_string(kept.join("log")).await?, "line", "files remain in kept folder");
    Ok(())
}

#[rstest]
#[case::exit_failure(|| ExitCode::FAILURE)]
#[case::panicked(unwind)]
fn failed_sync_body_keeps_its_folder_with_its_files(parent: io::Result<TempDir>, #[case] outcome: fn() -> ExitCode) -> Result<(), Failure> {
    let parent = parent?;
    let result = scoped_sync(parent.path(), |folder: &Path| fs_err::write(folder.join("log"), "line").map(|()| outcome()));
    let kept = kept_folder(parent.path(), result)?;
    assert_eq!(fs_err::read_to_string(kept.join("log"))?, "line", "files remain in kept folder");
    Ok(())
}

#[rstest]
#[tokio::test]
async fn async_folder_under_missing_parent_never_runs_body(parent: io::Result<TempDir>) -> io::Result<()> {
    let parent = parent?;
    let ran = Cell::new(false);
    let result = scoped(&parent.path().join("missing/parent"), async |_| ran.set(true)).await;
    assert_matches!(result, Err(Scope::Folder(error)) if error.kind() == io::ErrorKind::NotFound, "missing parent returns an I/O error before the body runs");
    assert!(!ran.get(), "the body never runs when its folder cannot be created");
    Ok(())
}

#[rstest]
fn sync_folder_under_missing_parent_never_runs_body(parent: io::Result<TempDir>) -> io::Result<()> {
    let parent = parent?;
    let ran = Cell::new(false);
    let result = scoped_sync(&parent.path().join("missing/parent"), |_| ran.set(true));
    assert_matches!(result, Err(Scope::Folder(error)) if error.kind() == io::ErrorKind::NotFound, "missing parent returns an I/O error before the body runs");
    assert!(!ran.get(), "the body never runs when its folder cannot be created");
    Ok(())
}

#[cfg(unix)]
#[tokio::test]
async fn isolated_command_clears_host_environment_and_sets_folder_directories() -> Result<(), Scope> {
    scoped(Path::new(env!("CARGO_TARGET_TMPDIR")), async |folder: &Path| -> Result<(), io::Error> {
        let canonical = fs_err::tokio::canonicalize(folder).await?;
        let output = isolated("sh", &canonical).args(["-c", r#"printf '%s\n' "$(pwd)" "$HOME" "$TMPDIR" "${CARGO_MANIFEST_DIR-UNSET}" "${PATH:+SET}""#]).stdin(Stdio::null()).output().await?;
        assert!(output.status.success(), "sh exited cleanly: {}", String::from_utf8_lossy(&output.stderr));
        assert_eq!(String::from_utf8_lossy(&output.stdout), format!("{dir}\n{dir}\n{dir}\nUNSET\nSET\n", dir = canonical.display()), "cwd, HOME, TMPDIR isolated; host env cleared; PATH preserved");
        Ok(())
    })
    .await
}
