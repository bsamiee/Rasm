use core::assert_matches;
use core::cell::Cell;
use std::io;
use std::path::Path;
use std::process::{ExitCode, Termination};

#[cfg(unix)]
use rasm_testing::process::isolated;
use rasm_testing::scope::{Scope, scoped, scoped_sync};
use rstest::{fixture, rstest};
use tempfile::TempDir;
use tokio::runtime::Builder;

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, derive_more::Display, derive_more::Error, derive_more::From)]
enum Failure {
    Io(io::Error),
    Scope(Scope),
    #[display("expected kept folder error, got success")]
    UnexpectedSuccess,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

enum Entry {
    Sync,
    Async,
}

impl Entry {
    fn run<T>(self, parent: &Path, sync: impl FnOnce(&Path) -> T, asynchronous: impl AsyncFnOnce(&Path) -> T) -> io::Result<Result<(), Scope>>
    where T: Termination {
        Ok(match self {
            Self::Sync => scoped_sync(parent, sync),
            Self::Async => Builder::new_current_thread().enable_all().build()?.block_on(scoped(parent, asynchronous)),
        })
    }
}

enum Outcome {
    Passed,
    Failed,
    Panicked,
}

impl Outcome {
    #[expect(clippy::panic, reason = "deliberately panics to verify scoped keeps the folder on unwind")]
    fn exit(&self) -> ExitCode {
        match self {
            Self::Passed => ExitCode::SUCCESS,
            Self::Failed => ExitCode::FAILURE,
            Self::Panicked => panic!("intentional failure after writing fixture file"),
        }
    }
}

#[fixture]
fn parent() -> io::Result<TempDir> {
    let target = Path::new(env!("CARGO_TARGET_TMPDIR"));
    TempDir::new_in(target)
}

#[rstest]
fn folder_cleanup_follows_body_outcome(
    parent: io::Result<TempDir>,
    #[values(Entry::Sync, Entry::Async)] entry: Entry,
    #[values(Outcome::Passed, Outcome::Failed, Outcome::Panicked)] outcome: Outcome,
) -> Result<(), Failure> {
    let parent = parent?;
    let (file, contents) = ("log", "line");
    let result = entry.run(
        parent.path(),
        |folder| fs_err::write(folder.join(file), contents).map(|()| outcome.exit()),
        async |folder| fs_err::tokio::write(folder.join(file), contents).await.map(|()| outcome.exit()),
    )?;
    match (outcome, result) {
        (Outcome::Passed, Ok(())) => {
            assert_matches!(fs_err::read_dir(parent.path())?.next().transpose()?, None, "folder removed after pass");
            Ok(())
        }
        (Outcome::Failed | Outcome::Panicked, Err(Scope::Kept { kept })) => {
            assert_eq!(kept.parent(), Some(parent.path()), "kept folder is under the fixture parent");
            assert_eq!(fs_err::read_to_string(kept.join(file))?, contents, "files remain in kept folder");
            Ok(())
        }
        (Outcome::Passed, Err(error @ Scope::Kept { .. })) | (Outcome::Passed | Outcome::Failed | Outcome::Panicked, Err(error @ Scope::Folder(_))) => Err(error.into()),
        (Outcome::Failed | Outcome::Panicked, Ok(())) => Err(Failure::UnexpectedSuccess),
    }
}

#[rstest]
fn missing_parent_prevents_body_from_running(parent: io::Result<TempDir>, #[values(Entry::Sync, Entry::Async)] entry: Entry) -> io::Result<()> {
    let parent = parent?;
    let ran = Cell::new(false);
    let result = entry.run(&parent.path().join("missing/parent"), |_| ran.set(true), async |_| ran.set(true))?;
    assert_matches!(result, Err(Scope::Folder(error)) if error.kind() == io::ErrorKind::NotFound, "missing parent returns an I/O error before the body runs");
    assert!(!ran.get(), "the body never runs when its folder cannot be created");
    Ok(())
}

#[cfg(unix)]
#[tokio::test]
async fn isolated_command_clears_host_environment_and_sets_folder_directories() -> Result<(), Scope> {
    scoped(Path::new(env!("CARGO_TARGET_TMPDIR")), async |folder: &Path| -> Result<(), io::Error> {
        let canonical = fs_err::tokio::canonicalize(folder).await?;
        let output = isolated("sh", &canonical).args(["-c", r#"printf '%s\n' "$(pwd)" "$HOME" "$TMPDIR" "${CARGO_MANIFEST_DIR-UNSET}" "${PATH:+SET}""#]).output().await?;
        assert!(output.status.success(), "sh exited cleanly: {}", String::from_utf8_lossy(&output.stderr));
        assert_eq!(String::from_utf8_lossy(&output.stdout), format!("{dir}\n{dir}\n{dir}\nUNSET\nSET\n", dir = canonical.display()), "cwd, HOME, TMPDIR isolated; host env cleared; PATH preserved");
        Ok(())
    })
    .await
}
