use core::time::Duration;
use std::sync::OnceLock;

use clap::Parser as _;
use rasm_boat::{ENDPOINT, EnvironmentPin, Provider, ProviderError};
use reqwest::Url;
use reqwest::blocking::Client;

use crate::errors::AppError;

// --- [VALUES] --------------------------------------------------------------------------

const API_KEY: &str = "BOATPARTY_BOAT_API_KEY";
const HTTP_TIMEOUT: Duration = Duration::from_mins(1);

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
    #[error("the provider rejected the request")]
    InvalidRequest(#[source] Box<clap::Error>),
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn connect() -> Result<Provider, AppError> {
    static HTTP: OnceLock<Client> = OnceLock::new();
    let Connection { api, key } = Connection::try_parse_from([env!("CARGO_PKG_NAME")]).map_err(|source| ConnectionError::InvalidRequest(Box::new(source)))?;
    let key = key.filter(|key| !key.is_empty()).ok_or(ConnectionError::Credentials)?;
    let client = HTTP
        .get_or_try_init(|| {
            Client::builder().user_agent(concat!(env!("CARGO_PKG_NAME"), "/", env!("CARGO_PKG_VERSION"))).http1_only().connect_timeout(Duration::from_secs(10)).timeout(HTTP_TIMEOUT).build()
        })
        .map_err(ProviderError::from)?;
    Ok(Provider::new(client.clone(), api, key.into()))
}

pub(crate) fn upload_timeout(bytes: u64) -> Duration { HTTP_TIMEOUT + Duration::from_secs(bytes / (16 * 1024)) }

pub(crate) fn environment_warning(pin: &EnvironmentPin, expected: Option<&str>, version: Option<u64>) -> Option<String> {
    let label = |name: Option<&str>, pin: Option<u64>| format!("{}{}", name.unwrap_or("none"), pin.map_or_default(|version| format!(" v{version}")));
    let held = pin.name.as_deref();
    let fits = pin.matches(expected, version) || expected.is_none() && (held, pin.version) == (Some("base"), Some(1));
    (!fits).then(|| format!("env: {} (expected {})", label(held, pin.version), label(expected, version)))
}
