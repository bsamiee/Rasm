use core::num::NonZero;
use core::time::Duration;
use std::ffi::OsStr;

use rasm_boat::{CreateSandbox, MachineSize};
use rasm_settings::{Document, Documents};
use serde::Deserialize;
use xxhash_rust::xxh3::{xxh3_64, xxh3_64_with_seed};

use crate::config::{NAME_PREFIX, ProjectName, SettingsError};
use crate::paths::Paths;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Default, Deserialize)]
#[serde(default)]
pub(crate) struct Profile<'state> {
    account: Identity,
    defaults: Settings,
    #[serde(skip)]
    state_directory: &'state OsStr,
}

#[derive(Debug, Default, Deserialize)]
struct Identity {
    machine: Option<ProjectName>,
}

impl Profile<'_> {
    pub(crate) const fn has_machine(&self) -> bool { self.account.machine.is_some() }

    pub(crate) fn for_project(self, name: &ProjectName, size: Option<MachineSize>) -> (String, Settings) {
        let reserved = NAME_PREFIX.len() + "--".len() + usize::MAX.ilog10().strict_cast::<usize>() + 1;
        let capacity = CreateSandbox::MAX_NAME_LENGTH - reserved - name.as_ref().len();
        let machine = self.account.machine.map_or_else(
            || {
                let user = u64::from(rustix::process::getuid().as_raw());
                let machine = xxh3_64_with_seed(rustix::system::uname().nodename().to_bytes(), user);
                let host = xxh3_64_with_seed(self.state_directory.as_encoded_bytes(), machine);
                format!("{host:016x}")
            },
            |machine| match machine.into_inner() {
                stated if stated.len() <= capacity => stated,
                stated => format!("{:016x}", xxh3_64(stated.as_bytes())),
            },
        );
        (format!("{name}-{machine}"), Settings { machine: size.unwrap_or(self.defaults.machine), ..self.defaults })
    }
}

#[derive(Debug, Clone, Copy, Default, Deserialize)]
#[serde(default)]
pub(crate) struct Settings {
    pub machine: MachineSize = MachineSize::Default,
    acquire_wait_seconds: u32 = 900,
    pub spares: u32 = 0,
    idle_minutes: u32 = 30,
    pub max_sandboxes: u32 = 16,
    min_thread_mib_per_second: Option<u32> = None,
}

impl Settings {
    pub(crate) fn acquire_wait(&self) -> Duration { Duration::from_secs(self.acquire_wait_seconds.into()) }

    pub(crate) fn idle_seconds(&self) -> Option<u64> { NonZero::new(self.idle_minutes).map(|minutes| Duration::from_mins(minutes.get().into()).as_secs()) }

    pub(crate) fn idle_ms(&self) -> Option<u64> { self.idle_seconds().map(|seconds| seconds * 1000) }

    pub(crate) fn is_slow(&self, speed: Option<u32>) -> Option<bool> { self.min_thread_mib_per_second.zip(speed).map(|(floor, speed)| speed < floor) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn load(paths: &Paths) -> Result<Profile<'_>, SettingsError> {
    let profile = Documents::load([Document::read_optional(&paths.config.join("account.toml"))]).map_err(SettingsError::Documents)?.unwrap_or_default();
    Ok(Profile { state_directory: paths.state.as_os_str(), ..profile })
}
