use core::assert_matches;
use core::cell::Cell;
use std::io;
#[cfg(unix)]
use std::os::unix::ffi::OsStrExt as _;
use std::path::Path;
use std::process::{ExitCode, Termination};

#[cfg(unix)]
use rasm_testing::process::isolated;
use rasm_testing::scope::{BodyFailure, Scope, scoped, scoped_sync};
use rstest::rstest;
use tempfile::TempDir;
use tokio::runtime::{Builder, Runtime};

// --- [FIXTURES] ------------------------------------------------------------------------

enum Entry {
    Sync,
    Async(Runtime),
}

impl Entry {
    fn asynchronous() -> io::Result<Self> { Builder::new_current_thread().enable_all().build().map(Self::Async) }

    fn run<T>(self, parent: &Path, sync: impl FnOnce(&Path) -> T, asynchronous: impl AsyncFnOnce(&Path) -> T) -> Result<(), Scope>
    where T: Termination {
        match self {
            Self::Sync => scoped_sync(parent, sync),
            Self::Async(runtime) => runtime.block_on(scoped(parent, asynchronous)),
        }
    }
}

#[derive(Debug)]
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

fn fixture_parent() -> io::Result<TempDir> { TempDir::new_in(env!("CARGO_TARGET_TMPDIR")) }

// --- [TESTS] ---------------------------------------------------------------------------

#[rstest]
fn folder_cleanup_follows_body_outcome(
    #[values(Ok(Entry::Sync), Entry::asynchronous())] entry: io::Result<Entry>,
    #[values(Outcome::Passed, Outcome::Failed, Outcome::Panicked)] outcome: Outcome,
) -> io::Result<()> {
    let parent = fixture_parent()?;
    let (file, contents) = ("log", "line");
    let result = entry?.run(
        parent.path(),
        |folder| fs_err::write(folder.join(file), contents).map(|()| outcome.exit()),
        async |folder| fs_err::tokio::write(folder.join(file), contents).await.map(|()| outcome.exit()),
    );
    match result {
        Ok(()) => {
            assert_matches!(outcome, Outcome::Passed, "folder cleanup follows a successful body");
            assert_matches!(fs_err::read_dir(parent.path())?.next().transpose()?, None, "folder removed after pass");
            Ok(())
        }
        Err(Scope::Kept { kept, failure }) => {
            assert_matches!((outcome, failure), (Outcome::Failed, BodyFailure::Exit(ExitCode::FAILURE)) | (Outcome::Panicked, BodyFailure::Panic(_)), "kept folder reports how the body failed");
            assert_eq!(kept.parent(), Some(parent.path()), "kept folder is under the fixture parent");
            assert_eq!(fs_err::read_to_string(kept.join(file))?, contents, "files remain in kept folder");
            Ok(())
        }
        Err(Scope::Folder(error) | Scope::Cleanup(error)) => Err(error),
    }
}

#[rstest]
fn missing_parent_prevents_body_from_running(#[values(Ok(Entry::Sync), Entry::asynchronous())] entry: io::Result<Entry>) -> io::Result<()> {
    let parent = fixture_parent()?;
    let ran = Cell::new(false);
    let result = entry?.run(&parent.path().join("missing/parent"), |_| ran.set(true), async |_| ran.set(true));
    assert_matches!(result, Err(Scope::Folder(error)) if error.kind() == io::ErrorKind::NotFound, "missing parent returns an I/O error before the body runs");
    assert!(!ran.get(), "the body never runs when its folder cannot be created");
    Ok(())
}

#[cfg(unix)]
#[tokio::test]
async fn isolated_command_clears_host_environment_and_sets_folder_directories() -> Result<(), Scope> {
    scoped(Path::new(env!("CARGO_TARGET_TMPDIR")), async |folder: &Path| -> Result<(), io::Error> {
        let canonical = fs_err::tokio::canonicalize(folder).await?;
        let output = isolated("sh", &canonical)?.args(["-c", r#"printf '%s\n' "$(pwd -P)" "$HOME" "$TMPDIR" "${CARGO_MANIFEST_DIR-UNSET}" "${PATH:+SET}""#]).output().await?;
        assert_eq!(output.status.code(), Some(0), "{}", String::from_utf8_lossy(&output.stderr));
        let directory = canonical.as_os_str().as_bytes();
        let expected = [directory, directory, directory, b"UNSET", b"SET", b""].join(&b'\n');
        assert_eq!(output.stdout, expected, "isolated cwd, HOME, TMPDIR, and environment");
        Ok(())
    })
    .await
}
