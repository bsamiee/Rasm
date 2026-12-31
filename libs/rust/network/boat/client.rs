use core::iter;
use core::num::NonZero;
use std::collections::HashSet;
use std::env;
use std::ffi::OsStr;
use std::sync::Arc;

use http::Method;
use itertools::Itertools as _;
use reqwest::blocking::{RequestBuilder, Response};
use serde::Deserialize;
use serde::de::DeserializeOwned;
use serde_json::json;
use url::Url;

use crate::account::{Environment, EnvironmentUpgrade, Limits};
use crate::lifecycle::{Deletion, SandboxAction, StopOperation, Transition, UpdateSandbox};
use crate::snapshots::SavedSnapshot;
use crate::{CreateSandbox, ErrorKind, ProviderError, Sandbox, payload};

// --- [VALUES] --------------------------------------------------------------------------

pub const ENDPOINT: &str = "https://boat.dev/api/v1";

const API_KEY_ENV: &str = "BOAT_API_KEY";
const API_URL_ENV: &str = "BOAT_API_URL";

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, derive_more::Debug)]
pub struct Client {
    pub(super) http: reqwest::blocking::Client,
    endpoint: Url,
    #[debug(skip)]
    key: Arc<str>,
    organization: Option<Arc<str>>,
}

impl Client {
    #[must_use]
    pub const fn new(http: reqwest::blocking::Client, endpoint: Url, key: Arc<str>) -> Self { Self { http, endpoint, key, organization: None } }

    pub fn from_env(http: reqwest::blocking::Client) -> Result<Self, ConnectionError> {
        let key = env::var_os(API_KEY_ENV).as_deref().and_then(OsStr::to_str).filter(|key| !key.is_empty()).map(Arc::from).ok_or(ConnectionError::Credentials)?;
        let endpoint = env::var_os(API_URL_ENV);
        let endpoint = endpoint.as_deref().map(|url| url.to_str().ok_or(ConnectionError::EndpointEncoding)).transpose()?.unwrap_or(ENDPOINT).parse()?;
        Ok(Self::new(http, endpoint, key))
    }

    #[must_use]
    pub fn in_organization(self, id: impl Into<Arc<str>>) -> Self { Self { organization: Some(id.into()), ..self } }

    #[must_use]
    pub fn sandbox(&self, id: impl Into<String>) -> SandboxClient { SandboxClient { client: self.clone(), id: id.into() } }

    // --- [ACCOUNT]

    pub fn limits(&self) -> Result<Limits, ProviderError> { reply(self.scoped(Method::GET, &["limits"])?.query(&[("include", "features")])) }

    pub fn environments(&self) -> Result<Vec<Environment>, ProviderError> { reply(self.scoped(Method::GET, &["environments"])?).map(payload!(environments)) }
    pub fn environment(&self, name: &str) -> Result<Option<Environment>, ProviderError> { Ok(self.environments()?.into_iter().find(|environment| environment.name == name)) }

    pub fn upgrade_environment(&self, id: &str, sandboxes: Option<&[&str]>) -> Result<EnvironmentUpgrade, ProviderError> {
        let body = sandboxes.map_or_else(|| json!({}), |ids| json!({ "agentIds": ids }));
        reply(self.scoped(Method::POST, &["environments", id, "upgrade"])?.json(&body))
    }

    // --- [SANDBOXES]

    pub fn sandboxes<'label>(&self, labels: impl IntoIterator<Item = (&'label str, &'label str)>, prefix: Option<&str>) -> impl Iterator<Item = Result<Sandbox, ProviderError>> {
        #[derive(Deserialize)]
        #[serde(rename_all = "camelCase")]
        struct PageInfo {
            next_cursor: Option<String>,
            has_more: bool,
        }
        #[derive(Deserialize)]
        #[serde(rename_all = "camelCase")]
        struct Listing {
            sandboxes: Vec<Sandbox>,
            page_info: Option<PageInfo>,
        }
        let labels = labels.into_iter().map(|(key, value)| ("label", format!("{key}={value}"))).collect_vec();
        let pages = iter::repeat(()).scan((Some(None::<String>), HashSet::new()), move |(next, seen), ()| {
            let cursor = next.take()?;
            let query = [("cursor", cursor.as_deref()), ("namePrefix", prefix), ("include", Some("environmentId"))];
            let page = self.scoped(Method::GET, &["sandboxes"]).and_then(|request| reply(request.query(&labels).query(&query)));
            seen.extend(cursor);
            let advance = |info: PageInfo| info.next_cursor.filter(|value| !value.is_empty() && !seen.contains(value)).ok_or(ErrorKind::InvalidResponse);
            Some(page.and_then(|Listing { sandboxes, page_info }| {
                *next = page_info.filter(|info| info.has_more).map(advance).transpose()?.map(Some);
                Ok(sandboxes)
            }))
        });
        pages.flatten_ok()
    }

    pub fn require(&self, id: &str) -> Result<Sandbox, ProviderError> { reply(self.request(Method::GET, ["sandboxes", id])?.query(&[("include", "environmentId")])).map(payload!(sandbox)) }
    pub fn get(&self, id: &str) -> Result<Option<Sandbox>, ProviderError> { found(self.require(id)) }

    pub fn create(&self, sandbox: &CreateSandbox<'_>, key: Option<&str>) -> Result<Sandbox, ProviderError> {
        reply(keyed(self.scoped(Method::POST, &["sandboxes"])?, key).json(sandbox)).map(payload!(sandbox))
    }

    pub fn create_many(&self, template: &str, count: NonZero<u16>, key: Option<&str>) -> Result<Vec<Sandbox>, ProviderError> {
        #[derive(Deserialize)]
        struct Created {
            sandbox: Option<Sandbox>,
            sandboxes: Option<Vec<Sandbox>>,
        }
        let body = json!({ "from": template, "count": count });
        let Created { sandbox, sandboxes } = reply(keyed(self.scoped(Method::POST, &["sandboxes"])?, key).json(&body))?;
        sandboxes.or_else(|| sandbox.map(|one| vec![one])).ok_or_else(|| ErrorKind::InvalidResponse.into())
    }

    pub fn update(&self, id: &str, changes: &UpdateSandbox<'_>) -> Result<Sandbox, ProviderError> { reply(self.request(Method::PATCH, ["sandboxes", id])?.json(changes)).map(payload!(sandbox)) }

    pub fn transition(&self, id: &str, action: &SandboxAction<'_>) -> Result<Transition, ProviderError> {
        let key = match action {
            SandboxAction::Fork { idempotency_key, .. } => *idempotency_key,
            SandboxAction::Stop { .. } | SandboxAction::Resume { .. } => None,
        };
        reply(keyed(self.request(Method::POST, ["sandboxes", id, action.into()])?, key).json(action))
    }

    pub fn stop_operation(&self, id: &str, operation: &str) -> Result<StopOperation, ProviderError> { reply(self.request(Method::GET, ["sandboxes", id, "stops", operation])?).map(payload!(stop)) }

    pub fn recover(&self, id: &str) -> Result<(), ProviderError> { send(self.request(Method::POST, ["sandboxes", id, "recover"])?).map(drop) }

    pub fn delete(&self, id: &str) -> Result<Option<Deletion>, ProviderError> {
        found(reply(self.request(Method::DELETE, ["sandboxes", id])?.header("X-Ascii-Confirm-Delete", id)).map(payload!(operation)))
    }

    pub fn deletion(&self, id: &str) -> Result<Deletion, ProviderError> { reply(self.request(Method::GET, ["deletion-operations", id])?).map(payload!(operation)) }

    // --- [SNAPSHOTS]

    pub fn save_snapshot(&self, sandbox: &str, name: &str, exact: bool) -> Result<SavedSnapshot, ProviderError> {
        let body = json!({ "sandboxId": sandbox, "name": name, "exact": exact });
        reply(self.request(Method::POST, ["saved-snapshots"])?.json(&body)).map(payload!(snapshot))
    }

    pub fn saved_snapshots(&self, prefix: Option<&str>) -> Result<Vec<SavedSnapshot>, ProviderError> {
        reply(self.scoped(Method::GET, &["saved-snapshots"])?.query(&[("include", Some("origin")), ("namePrefix", prefix)])).map(payload!(snapshots))
    }

    pub fn saved_snapshot(&self, name: &str) -> Result<Option<SavedSnapshot>, ProviderError> {
        found(reply(self.request(Method::GET, ["saved-snapshots", name])?.query(&[("include", "origin")])).map(payload!(snapshot)))
    }

    pub fn snapshot_file(&self, artifact: &str, path: &str) -> Result<Option<Response>, ProviderError> {
        found(send(self.request(Method::GET, ["snapshots", artifact, "files"])?.query(&[("path", path)])))
    }

    pub fn snapshot_json<T>(&self, artifact: &str, path: &str) -> Result<Option<T>, ProviderError>
    where T: DeserializeOwned {
        self.snapshot_file(artifact, path).or_else(|error| (*error.kind() == ErrorKind::SnapshotUnavailable).then_some(None).ok_or(error))?.map(|file| decode(&file.bytes()?)).transpose()
    }

    pub fn delete_saved_snapshot(&self, name: &str) -> Result<bool, ProviderError> { found(send(self.request(Method::DELETE, ["saved-snapshots", name])?)).map(|deleted| deleted.is_some()) }

    // --- [REQUESTS]

    pub(super) fn request(&self, method: Method, path: impl IntoIterator<Item = impl AsRef<str>>) -> Result<RequestBuilder, ProviderError> {
        let mut url = self.endpoint.clone();
        url.path_segments_mut().map_err(|()| ErrorKind::InvalidRequest)?.pop_if_empty().extend(path);
        Ok(self.http.request(method, url).bearer_auth(&self.key))
    }

    fn scoped(&self, method: Method, path: &[&str]) -> Result<RequestBuilder, ProviderError> { Ok(self.request(method, path)?.query(&[("org", self.organization.as_deref())])) }
}

#[derive(Debug, Clone)]
pub struct SandboxClient {
    pub client: Client,
    pub id: String,
}

#[derive(Debug, thiserror::Error, strum::IntoStaticStr)]
#[strum(serialize_all = "snake_case")]
pub enum ConnectionError {
    #[error("{API_KEY_ENV} holds no Boat API key")]
    Credentials,
    #[error("{API_URL_ENV} must hold a UTF-8 URL")]
    #[strum(serialize = "invalid_request")]
    EndpointEncoding,
    #[error("{API_URL_ENV} must hold a valid URL")]
    InvalidRequest(#[from] url::ParseError),
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn send(request: RequestBuilder) -> Result<Response, ProviderError> {
    let response = request.send()?;
    match response.error_for_status_ref() {
        Ok(_) => Ok(response),
        Err(_) => Err(ProviderError::refused(response)),
    }
}

pub(super) fn reply<T>(request: RequestBuilder) -> Result<T, ProviderError>
where T: DeserializeOwned {
    decode(&send(request)?.bytes()?)
}

pub(super) fn decode<T>(bytes: &[u8]) -> Result<T, ProviderError>
where T: DeserializeOwned {
    let mut reader = serde_json::Deserializer::from_slice(bytes);
    let decoded = serde_path_to_error::deserialize(&mut reader)?;
    reader.end().map_err(|error| serde_path_to_error::Error::new(serde_path_to_error::Track::new().path(), error))?;
    Ok(decoded)
}

fn keyed(request: RequestBuilder, key: Option<&str>) -> RequestBuilder {
    match key {
        Some(value) => request.header("Idempotency-Key", value),
        None => request,
    }
}

fn found<T>(answer: Result<T, ProviderError>) -> Result<Option<T>, ProviderError> { answer.map(Some).or_else(|error| error.is_missing().then_some(None).ok_or(error)) }
