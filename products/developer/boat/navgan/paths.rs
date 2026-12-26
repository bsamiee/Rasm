use std::env;
use std::path::PathBuf;

use etcetera::base_strategy::{BaseStrategy as _, Xdg};

use crate::SERVICE;
use crate::config::SettingsError;

// --- [VALUES] --------------------------------------------------------------------------

pub(crate) const HOME: &str = "BOATPARTY_HOME";

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub(crate) struct Paths {
    config: PathBuf,
    pub(crate) state: PathBuf,
    pub(crate) coordination: PathBuf,
    pub(crate) control: PathBuf,
}

impl Paths {
    pub(crate) fn from_env() -> Result<Self, SettingsError> {
        let stated = |name| env::var_os(name).filter(|value| !value.is_empty()).map(PathBuf::from);
        let located = match stated(HOME) {
            Some(home) if home.is_absolute() => Ok(Self::at(home.join("config"), home.join("state"))),
            Some(home) => Err(SettingsError::RelativeHome(home)),
            None => Xdg::new().map_err(SettingsError::NoHome).map(|folders| {
                let state = folders.state_dir().unwrap_or_else(|| folders.data_dir()).join(SERVICE);
                Self { coordination: folders.runtime_dir().map_or_else(|| state.clone(), |runtime| runtime.join(SERVICE)), ..Self::at(folders.config_dir().join(SERVICE), state) }
            }),
        }?;
        Ok(Self { control: stated("BOATPARTY_CONTROL_DIR").filter(|folder| folder.is_absolute()).unwrap_or(located.control), ..located })
    }

    fn at(config: PathBuf, state: PathBuf) -> Self { Self { config, coordination: state.clone(), state, control: format!("/tmp/{SERVICE}-{}", rustix::process::getuid()).into() } }

    pub(crate) fn account_file(&self) -> PathBuf { self.config.join("account.toml") }

    pub(crate) fn runs_file(&self) -> PathBuf { self.state.join("runs.jsonl") }

    pub(crate) fn ssh_key_file(&self) -> PathBuf { self.config.join("ssh/id_ed25519") }

    pub(crate) fn ssh_config_file(&self, sandbox_id: &str) -> PathBuf { self.state.join("ssh").join(sandbox_id).with_added_extension("conf") }
}
