use core::convert::identity;
use core::iter;
use core::num::NonZero;
use std::env;
use std::ffi::OsStr;
use std::sync::Arc;

use itertools::Itertools as _;
use reqwest::Method;
use reqwest::blocking::{RequestBuilder, Response};
use serde::de::DeserializeOwned;
use serde::{Deserialize, Serialize};
use serde_json::json;
use url::Url;

use crate::account::{Environment, EnvironmentUpgrade, Limits};
use crate::lifecycle::{AutoStop, Deletion, SandboxAction, StopOperation, Transition};
use crate::snapshots::SavedSnapshot;
use crate::{CreateSandbox, ErrorKind, ProviderError, Sandbox};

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

    pub fn limits(&self) -> Result<Limits, ProviderError> { self.request(Method::GET, &["limits"], |request| request.query(&[("include", "features")])) }

    pub fn environments(&self) -> Result<Vec<Environment>, ProviderError> { self.request(Method::GET, &["environments"], identity).map(payload!(environments)) }

    pub fn environment(&self, name: &str) -> Result<Option<Environment>, ProviderError> { Ok(self.environments()?.into_iter().find(|environment| environment.name == name)) }

    pub fn upgrade_environment(&self, id: &str, sandboxes: Option<&[&str]>) -> Result<EnvironmentUpgrade, ProviderError> {
        let body = sandboxes.map_or_else(|| json!({}), |ids| json!({ "agentIds": ids }));
        self.request(Method::POST, &["environments", id, "upgrade"], |request| request.json(&body))
    }

    pub fn sandboxes<'label>(&self, labels: impl IntoIterator<Item = (&'label str, &'label str)>, prefix: Option<&str>) -> impl Iterator<Item = Result<Sandbox, ProviderError>> {
        let labels = labels.into_iter().map(|(key, value)| ("label", format!("{key}={value}"))).collect_vec();
        let pages = iter::repeat(()).scan(Some(None::<String>), move |next, ()| {
            let cursor = next.take()?;
            let query = [("cursor", cursor.as_deref()), ("namePrefix", prefix), ("include", Some("environmentId"))];
            let advance = |info: PageInfo| info.next_cursor.filter(|value| !value.is_empty() && Some(value) != cursor.as_ref()).ok_or(ErrorKind::InvalidResponse);
            let page = self.request(Method::GET, &["sandboxes"], |request| request.query(&labels).query(&query));
            Some(page.and_then(|Listing { sandboxes, page_info }| {
                *next = page_info.filter(|info| info.has_more).map(advance).transpose()?.map(Some);
                Ok(sandboxes)
            }))
        });
        pages.flatten_ok()
    }

    pub fn require(&self, id: &str) -> Result<Sandbox, ProviderError> { self.request(Method::GET, &["sandboxes", id], |request| request.query(&[("include", "environmentId")])).map(payload!(sandbox)) }

    pub fn get(&self, id: &str) -> Result<Option<Sandbox>, ProviderError> { found(self.require(id)) }

    pub fn create(&self, sandbox: &CreateSandbox<'_>, key: Option<&str>) -> Result<Sandbox, ProviderError> {
        self.request(Method::POST, &["sandboxes"], |request| keyed(request, key).json(sandbox)).map(payload!(sandbox))
    }

    pub fn create_many(&self, template: &str, count: NonZero<u16>, key: Option<&str>) -> Result<Vec<Sandbox>, ProviderError> {
        #[derive(Deserialize)]
        struct Created {
            sandbox: Sandbox,
            sandboxes: Option<Vec<Sandbox>>,
        }
        let body = json!({ "from": template, "count": count });
        let Created { sandbox, sandboxes } = self.request(Method::POST, &["sandboxes"], |request| keyed(request, key).json(&body))?;
        Ok(sandboxes.unwrap_or_else(|| vec![sandbox]))
    }

    pub fn set_auto_stop(&self, id: &str, ttl_seconds: AutoStop, extend_only: bool) -> Result<Sandbox, ProviderError> {
        #[derive(Serialize)]
        #[serde(rename_all = "camelCase")]
        struct Schedule {
            ttl_seconds: AutoStop,
            #[serde(skip_serializing_if = "core::ops::Not::not")]
            extend_only: bool,
        }
        self.request(Method::PATCH, &["sandboxes", id], |request| request.json(&Schedule { ttl_seconds, extend_only })).map(payload!(sandbox))
    }

    pub fn transition(&self, id: &str, action: &SandboxAction<'_>) -> Result<Transition, ProviderError> {
        let key = match action {
            SandboxAction::Fork { idempotency_key, .. } => *idempotency_key,
            SandboxAction::Stop { .. } | SandboxAction::Resume { .. } => None,
        };
        self.request(Method::POST, &["sandboxes", id, action.into()], |request| keyed(request, key).json(action))
    }

    pub fn stop_operation(&self, id: &str, operation: &str) -> Result<StopOperation, ProviderError> { self.request(Method::GET, &["sandboxes", id, "stops", operation], identity).map(payload!(stop)) }

    pub fn recover(&self, id: &str) -> Result<(), ProviderError> { self.send(Method::POST, &["sandboxes", id, "recover"], identity).map(drop) }

    pub fn delete(&self, id: &str) -> Result<Option<Deletion>, ProviderError> {
        found(self.request(Method::DELETE, &["sandboxes", id], |request| request.header("X-Ascii-Confirm-Delete", id)).map(payload!(operation)))
    }

    pub fn deletion(&self, id: &str) -> Result<Deletion, ProviderError> { self.request(Method::GET, &["deletion-operations", id], identity).map(payload!(operation)) }

    pub fn save_snapshot(&self, sandbox: &str, name: &str, exact: bool) -> Result<SavedSnapshot, ProviderError> {
        let body = json!({ "sandboxId": sandbox, "name": name, "exact": exact });
        self.request(Method::POST, &["saved-snapshots"], |request| request.json(&body)).map(payload!(snapshot))
    }

    pub fn saved_snapshots(&self, prefix: Option<&str>) -> Result<Vec<SavedSnapshot>, ProviderError> {
        self.request(Method::GET, &["saved-snapshots"], |request| request.query(&[("include", Some("origin")), ("namePrefix", prefix)])).map(payload!(snapshots))
    }

    pub fn saved_snapshot(&self, name: &str) -> Result<Option<SavedSnapshot>, ProviderError> {
        found(self.request(Method::GET, &["saved-snapshots", name], |request| request.query(&[("include", "origin")])).map(payload!(snapshot)))
    }

    pub fn snapshot_file(&self, artifact: &str, path: &str) -> Result<Option<Response>, ProviderError> {
        found(self.send(Method::GET, &["snapshots", artifact, "files"], |request| request.query(&[("path", path)])))
    }

    pub fn snapshot_json<T>(&self, artifact: &str, path: &str) -> Result<Option<T>, ProviderError>
    where T: DeserializeOwned {
        self.snapshot_file(artifact, path).or_else(|error| (*error.kind() == ErrorKind::SnapshotUnavailable).then_some(None).ok_or(error))?.map(|file| decode(&file.bytes()?)).transpose()
    }

    pub fn delete_saved_snapshot(&self, name: &str) -> Result<bool, ProviderError> { found(self.send(Method::DELETE, &["saved-snapshots", name], identity)).map(|deleted| deleted.is_some()) }

    pub(super) fn request<T>(&self, method: Method, path: &[&str], prepare: impl FnOnce(RequestBuilder) -> RequestBuilder) -> Result<T, ProviderError>
    where T: DeserializeOwned {
        decode(&self.send(method, path, prepare)?.bytes()?)
    }

    pub(super) fn send(&self, method: Method, path: &[&str], prepare: impl FnOnce(RequestBuilder) -> RequestBuilder) -> Result<Response, ProviderError> {
        let mut url = self.endpoint.clone();
        url.path_segments_mut().map_err(|()| ErrorKind::InvalidRequest)?.pop_if_empty().extend(path);
        let org = self.organization.as_deref().filter(|_| matches!((&method, path), (_, ["limits" | "sandboxes"] | ["environments", ..]) | (&Method::GET, ["saved-snapshots"])));
        let request = self.http.request(method, url).bearer_auth(&self.key).query(&[("org", org)]);
        Self::accept(prepare(request).send()?)
    }

    pub(super) fn accept(response: Response) -> Result<Response, ProviderError> {
        match response.error_for_status_ref() {
            Ok(_) => Ok(response),
            Err(_) => Err(ProviderError::refused(response)),
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn keyed(request: RequestBuilder, key: Option<&str>) -> RequestBuilder {
    match key {
        Some(value) => request.header("Idempotency-Key", value),
        None => request,
    }
}

fn found<T>(answer: Result<T, ProviderError>) -> Result<Option<T>, ProviderError> { answer.map(Some).or_else(|error| error.is_missing().then_some(None).ok_or(error)) }

pub(super) fn decode<T>(bytes: &[u8]) -> Result<T, ProviderError>
where T: DeserializeOwned {
    let mut reader = serde_json::Deserializer::from_slice(bytes);
    let decoded = serde_path_to_error::deserialize(&mut reader)?;
    reader.end().map_err(|error| serde_path_to_error::Error::new(serde_path_to_error::Track::new().path(), error))?;
    Ok(decoded)
}
