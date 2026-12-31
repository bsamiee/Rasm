use core::fmt;
use core::time::Duration;

use rasm_boat::lifecycle::{EnvironmentPin, EnvironmentSelection};
use rasm_boat::{Client, ProviderError, Sandbox};
use serde::{Deserialize, Serialize};

use crate::account::Settings;
use crate::config::Config;
use crate::errors::AppError;
use crate::state::Role;

// --- [VALUES] --------------------------------------------------------------------------

pub(crate) const LABEL_NO_ENVIRONMENT: &str = namespaced!("no-env");

const HTTP_TIMEOUT: Duration = Duration::from_mins(1);

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, Serialize)]
pub(crate) struct ObservedEnvironment {
    #[serde(flatten)]
    pub(crate) pin: EnvironmentPin,
    #[serde(default, skip_serializing_if = "core::ops::Not::not")]
    credentials_omitted: bool,
}

impl ObservedEnvironment {
    pub(crate) fn matches(&self, expected: Option<&str>, version: Option<u64>) -> bool {
        match expected {
            None => self.pin.holds_creator_logins != Some(true) && (self.credentials_omitted || self.pin.name.is_none()),
            Some(_) => !self.credentials_omitted && self.pin.matches(expected, version),
        }
    }

    pub(crate) fn warning(&self, expected: Option<&str>, version: Option<u64>) -> Option<String> {
        fn label(name: Option<&str>, revision: Option<u64>) -> impl fmt::Display {
            fmt::from_fn(move |formatter| {
                formatter.write_str(name.unwrap_or("none"))?;
                revision.map_or(Ok(()), |number| write!(formatter, " v{number}"))
            })
        }
        let name = self.pin.name.as_deref().filter(|_| !self.credentials_omitted);
        (!self.matches(expected, version)).then(|| format!("env: {} (expected {})", label(name, name.and(self.pin.version)), label(expected, version)))
    }
}

impl From<&Sandbox> for ObservedEnvironment {
    fn from(value: &Sandbox) -> Self {
        let Sandbox { environment, labels, .. } = value;
        let credentials_omitted = environment.holds_creator_logins != Some(true) && labels.get(LABEL_NO_ENVIRONMENT).is_some_and(|label| label == "true");
        Self { pin: environment.clone(), credentials_omitted }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn connect() -> Result<Client, AppError> {
    let http = reqwest::blocking::Client::builder()
        .user_agent(concat!(env!("CARGO_PKG_NAME"), "/", env!("CARGO_PKG_VERSION")))
        .connect_timeout(Duration::from_secs(10))
        .timeout(HTTP_TIMEOUT)
        .build()
        .map_err(ProviderError::from)?;
    Ok(Client::from_env(http)?)
}

pub(crate) fn upload_timeout(bytes: u64) -> Duration { HTTP_TIMEOUT + Duration::from_secs(bytes / (16 * bytesize::KIB)) }

impl Role {
    pub(crate) fn ttl(self, settings: &Settings) -> Option<u64> {
        match self {
            Self::Builder => Some(Duration::from_hours(1).as_secs()),
            Self::Pool => settings.idle_seconds(),
        }
    }

    pub(crate) fn environment(self, config: &Config) -> EnvironmentSelection<'_> {
        let name = match self {
            Self::Pool => config.sandbox.environment.as_deref(),
            Self::Builder => config.base.environment.as_deref(),
        };
        EnvironmentSelection { name, omit_credentials: Some(name.is_none()) }
    }
}
