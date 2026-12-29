use core::iter;
use core::panic::Location;
use std::path::{Path, PathBuf};
use std::process::{Command, Output};
use std::{env, io};

use rasm_testing::fixtures::decoded;
use rasm_testing::process::isolated_sync;
use serde::Deserialize;
use serde::de::DeserializeOwned;
use serde_json::value::RawValue;

use super::boat::{Boat, ID};
use super::{Failure, Scratch, repository, write};

// --- [TYPES] ----------------------------------------------------------------------------

pub(crate) struct Setup {
    pub(crate) boat: Boat,
    pub(crate) scratch: Scratch,
    pub(crate) repo: PathBuf,
}

impl Setup {
    pub(crate) fn new(definition: &str) -> Result<Self, Failure> {
        let scratch = Scratch::new()?;
        let repo = repository(&scratch.path("app"))?;
        let setup = Self { boat: Boat::new(scratch.path("sandbox"))?, scratch, repo };
        write(&setup.repo.join("navgan.toml"), format!("[project]\nname = \"app\"\n{definition}"))?;
        setup.account("acquire_wait_seconds = 10")?;
        Ok(setup)
    }

    pub(crate) fn started() -> Result<Self, Failure> {
        let setup = Self::new("")?;
        setup.run(&["start"])?.exits(0);
        assert!(setup.scratch.settled(), "a helper of `start` still runs");
        Ok(setup)
    }

    pub(crate) fn account(&self, defaults: &str) -> io::Result<()> { write(&self.scratch.path("engine/config/account.toml"), format!("[account]\nmachine = \"m\"\n[defaults]\n{defaults}\n")) }

    pub(crate) fn sandbox(&self) -> PathBuf { self.scratch.path("sandbox").join(ID).join("app") }

    pub(crate) fn command(&self, link: Option<&Path>) -> io::Result<Command> {
        let fixtures = [self.scratch.path("bin"), Path::new(env!("CARGO_MANIFEST_DIR")).join("fixtures")];
        let search = iter::chain(link.and_then(Path::parent).map(Path::to_owned), fixtures);
        let path = env::join_paths(search.chain(env::var_os("PATH").iter().flat_map(env::split_paths))).map_err(io::Error::other)?;
        let mut command = isolated_sync("bash", &self.repo)?;
        command
            .args(["-c", r#"exec {hold}<"$1" && shift && flock -s "$hold" && exec "$@""#, "bash"])
            .arg(self.scratch.path("hold"))
            .arg(link.unwrap_or(Path::new(env!("CARGO_BIN_FILE_NAVGAN"))))
            .env("PATH", path)
            .envs(link.map(|_| ("NAVGAN_ROUTE", "1")))
            .envs([
                ("GIT_CONFIG_NOSYSTEM", "1"),
                ("BOAT_API_KEY", "boat_test_key"),
                ("BOAT_API_URL", &self.boat.url),
                ("NAVGAN_POLL_MS", "10"),
                ("NAVGAN_RUNNER_HYDRATING", "0"),
                ("NAVGAN_RUNNER_BOOT_ID", "fixture"),
                ("OTEL_SDK_DISABLED", "true"),
            ])
            .envs(
                [
                    ("HOME", "home"),
                    ("TMPDIR", "tmp"),
                    ("NAVGAN_RUNNER_SHM", "shm"),
                    ("NAVGAN_HOME", "engine"),
                    ("NAVGAN_CONTROL_DIR", "control"),
                    ("SANDBOX", "sandbox"),
                    ("NAVGAN_RUNNER_CGROUP_ROOT", "cgroups"),
                    ("CALLS", "calls"),
                ]
                .map(|(name, folder)| (name, self.scratch.path(folder))),
            );
        Ok(command)
    }

    pub(crate) fn run(&self, args: &[&str]) -> io::Result<Ran> { self.run_with(|call| call.args(args)) }

    pub(crate) fn run_with(&self, change: impl FnOnce(&mut Command) -> &mut Command) -> io::Result<Ran> { change(&mut self.command(None)?).output().map(Ran) }

    pub(crate) fn state_file(&self) -> PathBuf { self.scratch.path("engine/state/app-m/state.json") }

    pub(crate) fn members<T>(&self) -> Result<Vec<T>, Failure>
    where T: DeserializeOwned {
        #[derive(Deserialize)]
        struct Status<T> {
            members: Vec<T>,
        }

        Ok(self.run(&["--json", "status"])?.exits(0).decode::<Status<T>>()?.members)
    }

    #[track_caller]
    pub(crate) fn record<T>(&self) -> Result<T, Failure>
    where T: DeserializeOwned {
        #[derive(Deserialize)]
        #[serde(tag = "kind", rename_all = "snake_case")]
        enum Recorded<T> {
            Run(T),
            #[serde(other)]
            Other,
        }

        fs_err::read_to_string(self.scratch.path("engine/state/runs.jsonl"))?
            .lines()
            .rev()
            .find_map(|line| match decoded(line.as_bytes()) {
                Ok(Recorded::Run(record)) => Some(Ok(record)),
                Ok(Recorded::Other) => None,
                Err(error) => Some(Err(error.into())),
            })
            .ok_or(Location::caller())?
    }
}

#[derive(derive_more::Debug)]
#[debug("{}\n--- stdout\n{}\n--- stderr\n{}", self.0.status, self.stdout(), self.stderr())]
pub(crate) struct Ran(pub(crate) Output);

impl Ran {
    pub(crate) fn stdout(&self) -> std::borrow::Cow<'_, str> { String::from_utf8_lossy(&self.0.stdout) }

    pub(crate) fn stderr(&self) -> std::borrow::Cow<'_, str> { String::from_utf8_lossy(&self.0.stderr) }

    #[track_caller]
    pub(crate) fn exits(self, code: i32) -> Self {
        assert_eq!(self.0.status.code(), Some(code), "{self:?}");
        self
    }

    #[track_caller]
    pub(crate) fn fails(self, code: &str) -> Result<(), Failure> {
        #[derive(Deserialize)]
        struct Refusal {
            error: ErrorCode,
        }

        #[derive(Deserialize)]
        struct ErrorCode {
            code: String,
        }

        let ran = self.exits(125);
        assert_eq!(ran.decode::<Refusal>()?.error.code, code, "{ran:?}");
        Ok(())
    }

    #[track_caller]
    pub(crate) fn decode<'output, T>(&'output self) -> Result<T, Failure>
    where T: Deserialize<'output> {
        let final_frame = serde_json::Deserializer::from_slice(&self.0.stdout).into_iter::<&RawValue>().try_fold(None, |_, frame| frame.map(Some))?.ok_or(Location::caller())?;
        decoded(final_frame.get().as_bytes()).map_err(Failure::from)
    }
}
