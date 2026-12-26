use core::fmt;
use core::time::Duration;

use clap::Parser as _;
use rasm_boat::lifecycle::EnvironmentPin;
use rasm_boat::{Client, ENDPOINT, ProviderError, Sandbox};
use reqwest::Url;
use serde::{Deserialize, Serialize};

use crate::errors::AppError;

// --- [VALUES] --------------------------------------------------------------------------

const API_KEY: &str = "BOATPARTY_BOAT_API_KEY";
const HTTP_TIMEOUT: Duration = Duration::from_mins(1);
pub(crate) const LABEL_NO_ENVIRONMENT: &str = "boatparty.no-env";

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(clap::Parser)]
struct Connection {
    #[arg(long, env = "BOATPARTY_BOAT_API_URL", default_value = ENDPOINT)]
    api: Url,
    #[arg(long, env = API_KEY)]
    key: Option<String>,
}

#[derive(Debug, thiserror::Error, strum::IntoStaticStr)]
#[strum(serialize_all = "snake_case")]
pub(crate) enum ConnectionError {
    #[error("{API_KEY} holds no boat API key")]
    Credentials,
    #[error("the Boat connection settings are invalid")]
    InvalidRequest(#[source] Box<clap::Error>),
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, Serialize)]
pub(crate) struct ObservedEnvironment {
    #[serde(flatten)]
    pub(crate) pin: EnvironmentPin,
    #[serde(default, skip_serializing_if = "core::ops::Not::not")]
    credentials_omitted: bool,
}

impl From<&Sandbox> for ObservedEnvironment {
    fn from(value: &Sandbox) -> Self {
        let Sandbox { environment, labels, .. } = value;
        let credentials_omitted = environment.holds_creator_logins != Some(true) && labels.get(LABEL_NO_ENVIRONMENT).is_some_and(|label| label == "true");
        Self { pin: environment.clone(), credentials_omitted }
    }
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

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn connect() -> Result<Client, AppError> {
    let Connection { api, key } = Connection::try_parse_from([env!("CARGO_PKG_NAME")]).map_err(|source| ConnectionError::InvalidRequest(Box::new(source)))?;
    let key = key.filter(|key| !key.is_empty()).ok_or(ConnectionError::Credentials)?;
    let http = reqwest::blocking::Client::builder()
        .user_agent(concat!(env!("CARGO_PKG_NAME"), "/", env!("CARGO_PKG_VERSION")))
        .connect_timeout(Duration::from_secs(10))
        .timeout(HTTP_TIMEOUT)
        .build()
        .map_err(ProviderError::from)?;
    Ok(Client::new(http, api, key.into()))
}

pub(crate) fn upload_timeout(bytes: u64) -> Duration { HTTP_TIMEOUT + Duration::from_secs(bytes / (16 * 1024)) }
