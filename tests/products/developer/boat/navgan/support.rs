use core::panic::Location;
use core::time::Duration;
use std::ffi::{OsStr, OsString};
use std::fs::{Permissions, TryLockError};
use std::os::unix::fs::PermissionsExt as _;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::{env, io, thread};

use backon::{BlockingRetryable as _, ConstantBuilder};
use fs_err::File;
use rasm_testing::process::isolated_sync;
use serde::Deserialize;
use tempfile::TempDir;
use tokio::time::Instant;

// --- [MODULES] --------------------------------------------------------------------------

pub(crate) mod boat;
pub(crate) mod setup;

// --- [TYPES] ----------------------------------------------------------------------------

#[derive(Debug, derive_more::From, thiserror::Error)]
pub(crate) enum Failure {
    #[error(transparent)]
    Io(io::Error),
    #[error(transparent)]
    Json(serde_json::Error),
    #[error(transparent)]
    Decode(serde_path_to_error::Error<serde_json::Error>),
    #[error("no value at {0}")]
    Absent(&'static Location<'static>),
    #[from(ignore)]
    #[error("git {args} failed: {stderr}")]
    Git { args: String, stderr: String },
}

pub(crate) struct Scratch(TempDir);

impl Scratch {
    fn new() -> io::Result<Self> {
        let scratch = TempDir::with_prefix_in("navgan-", "/tmp")?;
        ["home", "tmp", "shm", "bin", "hold", "sandbox"].into_iter().try_for_each(|folder| fs_err::create_dir(scratch.path().join(folder)))?;
        Ok(Self(scratch))
    }

    pub(crate) fn path(&self, name: &str) -> PathBuf { self.0.path().join(name) }

    pub(crate) fn command(&self, program: impl AsRef<OsStr>) -> io::Result<Command> {
        let mut command = isolated_sync("bash", self.0.path())?;
        command
            .args(["-c", r#"exec {hold}<"$1" && shift && flock -s "$hold" && exec "$@""#, "bash"])
            .arg(self.path("hold"))
            .arg(program)
            .env("PATH", self.search(None)?)
            .envs([("HOME", "home"), ("TMPDIR", "tmp"), ("BOATPARTY_RUNNER_SHM", "shm")].map(|(name, folder)| (name, self.path(folder))))
            .env("GIT_CONFIG_NOSYSTEM", "1");
        Ok(command)
    }

    pub(crate) fn search(&self, links: Option<&Path>) -> io::Result<OsString> {
        let inherited = env::var_os("PATH");
        let fixtures = [self.path("bin"), Path::new(env!("CARGO_MANIFEST_DIR")).join("fixtures")];
        env::join_paths(links.into_iter().map(Path::to_owned).chain(fixtures).chain(inherited.iter().flat_map(env::split_paths))).map_err(io::Error::other)
    }

    pub(crate) fn settled(&self) -> bool {
        let deadline = Instant::now() + Duration::from_secs(10);
        File::open(self.path("hold")).is_ok_and(|hold| {
            (|| hold.try_lock())
                .retry(ConstantBuilder::new().with_delay(Duration::from_millis(10)).without_max_times())
                .when(|error| matches!(error, TryLockError::WouldBlock) && Instant::now() < deadline)
                .call()
                .is_ok()
        })
    }

    pub(crate) fn tool(&self, name: &str, script: &str) -> io::Result<()> {
        let path = self.path("bin").join(name);
        fs_err::write(&path, format!("#!/usr/bin/env bash\n{script}\n"))?;
        fs_err::set_permissions(&path, Permissions::from_mode(0o755))
    }
}

impl Drop for Scratch {
    fn drop(&mut self) {
        let settled = self.settled();
        assert!(settled || thread::panicking(), "processes still hold {}", self.path("hold").display());
    }
}

// --- [OPERATIONS] -----------------------------------------------------------------------

pub(crate) fn decoded<'input, T>(bytes: &'input [u8]) -> Result<T, Failure>
where T: Deserialize<'input> {
    let mut input = serde_json::Deserializer::from_slice(bytes);
    let value = serde_path_to_error::deserialize(&mut input)?;
    input.end()?;
    Ok(value)
}

pub(crate) fn write(file: &Path, bytes: impl AsRef<[u8]>) -> io::Result<()> { file.parent().map_or(Ok(()), fs_err::create_dir_all).and_then(|()| fs_err::write(file, bytes)) }

pub(crate) fn git(dir: &Path, args: &[&str]) -> Result<String, Failure> {
    let identity = ["GIT_AUTHOR_NAME", "GIT_AUTHOR_EMAIL", "GIT_COMMITTER_NAME", "GIT_COMMITTER_EMAIL"].map(|name| (name, "fixture"));
    let output = isolated_sync("git", dir)?.args(args).env("GIT_CONFIG_NOSYSTEM", "1").env("GIT_CONFIG_GLOBAL", "/dev/null").envs(identity).output()?;
    output.status.success().ok_or_else(|| Failure::Git { args: args.join(" "), stderr: String::from_utf8_lossy(&output.stderr).into_owned() })?;
    Ok(String::from_utf8_lossy(&output.stdout).trim().to_owned())
}

pub(crate) fn commit(dir: &Path, message: &str) -> Result<(), Failure> {
    git(dir, &["add", "-A"])?;
    git(dir, &["commit", "-qm", message]).map(drop)
}

fn repository(dir: &Path) -> Result<PathBuf, Failure> {
    [("a.txt", "one\n"), ("dir/b.txt", "two\n"), (".gitignore", "ignored/\n"), ("ignored/big.bin", "not synced\n")].into_iter().try_for_each(|(name, text)| write(&dir.join(name), text))?;
    git(dir, &["init", "-q", "-b", "main"])?;
    commit(dir, "base")?;
    Ok(fs_err::canonicalize(dir)?)
}
