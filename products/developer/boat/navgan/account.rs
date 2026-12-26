use core::num::NonZero;
use core::time::Duration;

use rasm_boat::MachineSize;
use rasm_settings::Document;
use serde::Deserialize;

use crate::config::{ProjectName, SettingsError};
use crate::paths::Paths;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Default, Deserialize)]
#[serde(default)]
pub(crate) struct Account {
    account: Identity,
    defaults: Settings,
}

#[derive(Debug, Default, Deserialize)]
#[serde(default)]
struct Identity {
    machine: Option<String>,
}

impl Account {
    pub(crate) const fn has_machine(&self) -> bool { self.account.machine.is_some() }

    pub(crate) fn for_project(self, name: &ProjectName, size: Option<MachineSize>) -> Result<(String, Settings), SettingsError> {
        let name = match self.account.machine {
            Some(machine) => format!("{name}-{machine}").parse::<ProjectName>().map_err(|source| SettingsError::Machine { machine, source })?.into_inner(),
            None => name.to_string(),
        };
        Ok((name, Settings { machine: size.unwrap_or(self.defaults.machine), ..self.defaults }))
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

pub(crate) fn load(paths: &Paths) -> Result<Account, SettingsError> { Ok(Document::read_optional(paths.account_file())?.map(|document| document.decode()).transpose()?.unwrap_or_default()) }
