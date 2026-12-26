use core::panic::Location;
use std::io;
use std::path::PathBuf;
use std::process::{Command, Output};

use serde::Deserialize;
use serde::de::DeserializeOwned;
use serde_json::value::RawValue;

use super::boat::Boat;
use super::{Failure, Scratch, repository, write};

// --- [TYPES] ----------------------------------------------------------------------------

pub(crate) struct Setup {
    pub(crate) scratch: Scratch,
    pub(crate) boat: Boat,
    pub(crate) repo: PathBuf,
}

impl Setup {
    pub(crate) fn new(definition: &str) -> Result<Self, Failure> {
        let scratch = Scratch::new()?;
        let repo = repository(&scratch.path("app"))?;
        let disk = scratch.path("sandbox");
        fs_err::create_dir(&disk)?;
        let setup = Self { boat: Boat::new(disk)?, scratch, repo };
        write(&setup.repo.join("boatparty.toml"), format!("[project]\nname = \"app\"\n{definition}"))?;
        setup.account("machine = \"m\"", "acquire_wait_seconds = 10")?;
        Ok(setup)
    }

    pub(crate) fn started(definition: &str) -> Result<Self, Failure> {
        let setup = Self::new(definition)?;
        setup.run(&["start"])?.succeeded();
        assert!(setup.scratch.settled(), "a helper of `start` still runs");
        Ok(setup)
    }

    pub(crate) fn account(&self, account: &str, defaults: &str) -> io::Result<()> { write(&self.scratch.path("engine/config/account.toml"), format!("[account]\n{account}\n[defaults]\n{defaults}\n")) }

    pub(crate) fn sandbox(&self) -> PathBuf { self.scratch.path("sandbox/app") }

    pub(crate) fn guest<'command>(&self, command: &'command mut Command, folder: &str) -> &'command mut Command {
        let home = self.scratch.path(folder);
        command.env("SANDBOX", &home).env("BOATPARTY_RUNNER_REPO", home.join("app")).env("BOATPARTY_RUNNER_STATE", home.join(".boatparty")).env("BOATPARTY_RUNNER_HOME", home)
    }

    pub(crate) fn command(&self, program: &str) -> io::Result<Command> {
        let mut command = self.scratch.command(program)?;
        self.guest(&mut command, "sandbox")
            .current_dir(&self.repo)
            .envs([
                ("BOATPARTY_BOAT_API_KEY", "boat_test_key"),
                ("BOATPARTY_BOAT_API_URL", &self.boat.url),
                ("BOATPARTY_POLL_MS", "10"),
                ("BOATPARTY_RUNNER_HYDRATING", "0"),
                ("BOATPARTY_RUNNER_BOOT_ID", "fixture"),
                ("OTEL_SDK_DISABLED", "true"),
            ])
            .envs(
                [("BOATPARTY_HOME", "engine"), ("BOATPARTY_CONTROL_DIR", "control"), ("BOATPARTY_RUNNER_JOBS", "jobs"), ("BOATPARTY_RUNNER_CGROUP_ROOT", "cgroups"), ("CALLS", "calls")]
                    .map(|(name, path)| (name, self.scratch.path(path))),
            );
        Ok(command)
    }

    fn navgan(&self, args: &[&str]) -> io::Result<Command> {
        let mut command = self.command(env!("CARGO_BIN_FILE_NAVGAN"))?;
        command.args(args);
        Ok(command)
    }

    pub(crate) fn run(&self, args: &[&str]) -> io::Result<Ran> { self.navgan(args)?.output().map(Ran) }

    pub(crate) fn run_with(&self, args: &[&str], change: impl FnOnce(&mut Command) -> &mut Command) -> io::Result<Ran> { change(&mut self.navgan(args)?).output().map(Ran) }

    pub(crate) fn state_file(&self) -> PathBuf { self.scratch.path("engine/state/app-m/state.json") }

    pub(crate) fn members<T: DeserializeOwned>(&self) -> Result<Vec<T>, Failure> {
        #[derive(Deserialize)]
        struct Status<T> {
            members: Vec<T>,
        }

        Ok(self.run(&["--json", "status"])?.succeeded().decode::<Status<T>>()?.members)
    }

    #[track_caller]
    pub(crate) fn record<T: DeserializeOwned>(&self) -> Result<T, Failure> {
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
            .find_map(|line| match serde_json::from_str(line) {
                Ok(Recorded::Run(record)) => Some(Ok(record)),
                Ok(Recorded::Other) => None,
                Err(error) => Some(Err(error.into())),
            })
            .ok_or(Location::caller())?
    }
}

pub(crate) struct Ran(pub(crate) Output);

impl core::fmt::Debug for Ran {
    fn fmt(&self, formatter: &mut core::fmt::Formatter<'_>) -> core::fmt::Result { write!(formatter, "{}\n--- stdout\n{}\n--- stderr\n{}", self.0.status, self.stdout(), self.stderr()) }
}

impl Ran {
    pub(crate) fn stdout(&self) -> std::borrow::Cow<'_, str> { String::from_utf8_lossy(&self.0.stdout) }

    pub(crate) fn stderr(&self) -> std::borrow::Cow<'_, str> { String::from_utf8_lossy(&self.0.stderr) }

    #[track_caller]
    pub(crate) fn exits(self, code: i32) -> Self {
        assert_eq!(self.0.status.code(), Some(code), "{self:?}");
        self
    }

    #[track_caller]
    pub(crate) fn succeeded(self) -> Self { self.exits(0) }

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
    pub(crate) fn decode<'output, T: Deserialize<'output>>(&'output self) -> Result<T, Failure> {
        let final_frame = serde_json::Deserializer::from_slice(&self.0.stdout).into_iter::<&RawValue>().try_fold(None, |_, frame| frame.map(Some))?.ok_or(Location::caller())?;
        Ok(serde_json::from_str(final_frame.get())?)
    }
}
