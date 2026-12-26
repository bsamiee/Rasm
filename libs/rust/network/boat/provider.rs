use core::convert::identity;
use core::iter;
use core::net::{IpAddr, SocketAddr};
use core::time::Duration;
use std::path::Path;
use std::sync::Arc;

use fs_err::File;
use itertools::Itertools as _;
use jiff::Timestamp;
use reqwest::Method;
use reqwest::blocking::{Client, RequestBuilder, Response};
use reqwest::header::RETRY_AFTER;
use serde::de::{DeserializeOwned, IgnoredAny};
use serde::{Deserialize, Serialize};
use serde_json::json;
use url::Url;

use crate::errors::{Cause, ErrorKind, ProviderError};
use crate::sandbox::{CreateSandbox, Deletion, Environment, Sandbox};

// --- [VALUES] --------------------------------------------------------------------------

pub const ENDPOINT: &str = "https://boat.dev/api/v1";

const FILE_URL_LIFETIME: Duration = Duration::from_mins(15);

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, derive_more::Debug)]
pub struct Provider {
    client: Client,
    endpoint: Url,
    #[debug(skip)]
    key: Arc<str>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct PageInfo {
    next_cursor: Option<String>,
    has_more: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Listed {
    sandboxes: Vec<Sandbox>,
    page_info: Option<PageInfo>,
}

#[derive(Debug, Serialize, Deserialize)]
pub struct HostedPort {
    pub port: u16,
    pub url: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, strum::Display)]
#[serde(rename_all = "lowercase")]
#[strum(serialize_all = "lowercase")]
pub enum StartWindow {
    Minute,
    Hour,
    Day,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct WindowUsage {
    pub limit: u64,
    pub used: u64,
    pub remaining: u64,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Deserialize)]
pub struct StartUsage {
    pub minute: Option<WindowUsage>,
    pub hour: Option<WindowUsage>,
    pub day: Option<WindowUsage>,
}

#[derive(Debug, Clone, Copy, PartialEq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AccountLimits {
    pub active_sandboxes: u64,
    pub max_active_sandboxes: u64,
    pub starts: Option<StartUsage>,
    pub next_start_dollars: Option<f64>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum SnapshotStatus {
    Saving,
    Ready,
    Failed,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SavedSnapshot {
    pub name: String,
    pub status: SnapshotStatus,
    pub error: Option<String>,
    #[serde(rename = "sourceSandboxId")]
    pub source_id: Option<String>,
    pub saved_at: Option<Timestamp>,
    #[serde(rename = "snapshotId")]
    pub artifact: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, strum::IntoStaticStr)]
#[strum(serialize_all = "kebab-case")]
pub enum FileDirection {
    #[strum(serialize = "upload-url")]
    Upload,
    #[strum(serialize = "download-url")]
    Download,
}

macro_rules! envelope {
    ($($name:ident { $field:ident: $value:ty }),+ $(,)?) => {
        $(
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct $name {
                $field: $value,
            }
        )+
    };
}

envelope!(
    Environments { environments: Vec<Environment> },
    SandboxReply { sandbox: Sandbox },
    DeletionReply { operation: Deletion },
    SnapshotReply { snapshot: SavedSnapshot },
    DesktopLink { desktop_url: String },
    FileLink { url: String },
);

impl Provider {
    #[must_use]
    pub const fn new(client: Client, endpoint: Url, key: Arc<str>) -> Self { Self { client, endpoint, key } }

    // --- [ACCOUNT] ---------------------------------------------------------------------

    pub fn limits(&self) -> Result<AccountLimits, ProviderError> { self.request(Method::GET, &["limits"], identity) }

    // --- [ENVIRONMENTS] ----------------------------------------------------------------

    pub fn environments(&self) -> Result<Vec<Environment>, ProviderError> { self.request(Method::GET, &["environments"], identity).map(|Environments { environments }| environments) }

    pub fn upgrade_environment(&self, id: &str, sandbox: &str) -> Result<(), ProviderError> {
        #[derive(Deserialize)]
        struct Upgrade {
            success: bool,
            failed: u64,
        }
        let Upgrade { success, failed } = self.request(Method::POST, &["environments", id, "upgrade"], |request| request.json(&json!({ "agentIds": [sandbox] })))?;
        (success && failed == 0).ok_or_else(|| ProviderError::caused(ErrorKind::Conflict, Cause::UpgradeRefused))
    }

    // --- [SANDBOXES] -------------------------------------------------------------------

    pub fn list<'label>(&self, labels: impl IntoIterator<Item = (&'label str, &'label str)>) -> Result<Vec<Sandbox>, ProviderError> {
        let labels = labels.into_iter().map(|(key, value)| ("label", format!("{key}={value}"))).collect::<Vec<_>>();
        let page = |cursor: Option<&str>| {
            let query = [("limit", Some("200")), ("cursor", cursor)];
            let Listed { sandboxes, page_info } = self.request(Method::GET, &["sandboxes"], |request| request.query(&labels).query(&query))?;
            let next = page_info.filter(|info| info.has_more).map(|info| info.next_cursor.filter(|next| Some(next.as_str()) != cursor).ok_or(ErrorKind::InvalidResponse)).transpose()?;
            Ok((sandboxes, next))
        };
        iter::successors(Some(page(None)), |last| Some(page(Some(last.as_ref().ok()?.1.as_deref()?)))).map_ok(|(sandboxes, _)| sandboxes).flatten_ok().collect()
    }

    pub fn get(&self, id: &str) -> Result<Sandbox, ProviderError> {
        found(self.request(Method::GET, &["sandboxes", id], identity)).map(|reply| reply.map_or_else(|| Sandbox::gone(id.to_owned()), |SandboxReply { sandbox }| sandbox))
    }

    pub fn create(&self, sandbox: &CreateSandbox) -> Result<Sandbox, ProviderError> {
        self.request(Method::POST, &["sandboxes"], |request| request.header("Idempotency-Key", &sandbox.idempotency_key).json(sandbox)).map(|SandboxReply { sandbox }| sandbox)
    }

    pub fn set_auto_stop(&self, id: &str, ttl_seconds: Option<u64>) -> Result<Sandbox, ProviderError> {
        self.request(Method::PATCH, &["sandboxes", id], |request| request.json(&json!({ "ttlSeconds": ttl_seconds }))).map(|SandboxReply { sandbox }| sandbox)
    }

    pub fn delete(&self, id: &str) -> Result<Deletion, ProviderError> {
        self.request(Method::DELETE, &["sandboxes", id], |request| request.header("X-Ascii-Confirm-Delete", id)).map(|DeletionReply { operation }| operation)
    }

    pub fn deletion(&self, operation_id: &str) -> Result<Deletion, ProviderError> {
        self.request(Method::GET, &["deletion-operations", operation_id], identity).map(|DeletionReply { operation }| operation)
    }

    // --- [ACCESS] ----------------------------------------------------------------------

    pub fn authorize_ssh_key(&self, id: &str, public_key: &str) -> Result<(SocketAddr, String), ProviderError> {
        #[derive(Deserialize)]
        #[serde(rename_all = "camelCase")]
        struct Authorized {
            machine_ip: Option<IpAddr>,
            ssh_endpoint: Option<SocketAddr>,
            ssh_user: String,
        }
        let Authorized { machine_ip, ssh_endpoint, ssh_user } = self.request(Method::POST, &["sandboxes", id, "sshkey"], |request| request.json(&json!({ "key": public_key })))?;
        Ok((ssh_endpoint.or_else(|| machine_ip.map(|ip| SocketAddr::new(ip, 22))).ok_or(ErrorKind::InvalidResponse)?, ssh_user))
    }

    pub fn desktop_link(&self, id: &str) -> Result<String, ProviderError> {
        self.request(Method::POST, &["sandboxes", id, "desktop"], |request| request.json(&json!({}))).map(|DesktopLink { desktop_url }| desktop_url)
    }

    pub fn host_port(&self, id: &str, port: u16, localhost: bool) -> Result<HostedPort, ProviderError> {
        #[derive(Serialize)]
        struct Host {
            port: u16,
            #[serde(skip_serializing_if = "core::ops::Not::not")]
            localhost: bool,
        }
        self.request(Method::POST, &["sandboxes", id, "host"], |request| request.json(&Host { port, localhost }))
    }

    // --- [FILES] -----------------------------------------------------------------------

    pub fn signed_file_url(&self, direction: FileDirection, id: &str, path: &str, lifetime: Duration) -> Result<String, ProviderError> {
        self.request(Method::POST, &["sandboxes", id, "files", direction.into()], |request| request.json(&json!({ "path": path, "ttlSeconds": lifetime.as_secs() }))).map(|FileLink { url }| url)
    }

    pub fn upload_file(&self, id: &str, remote_path: &str, file: &Path, timeout: impl FnOnce(u64) -> Duration) -> Result<(), ProviderError> {
        let url = self.signed_file_url(FileDirection::Upload, id, remote_path, FILE_URL_LIFETIME)?;
        let body = File::open(file)?;
        let limit = timeout(body.metadata()?.len());
        self.client.put(url).timeout(limit).body(body.into_parts().0).send()?.error_for_status().map(drop).map_err(ProviderError::from)
    }

    pub fn download_file(&self, id: &str, remote_path: &str, file: &Path) -> Result<(), ProviderError> {
        let url = self.signed_file_url(FileDirection::Download, id, remote_path, FILE_URL_LIFETIME)?;
        self.client.get(url).send()?.error_for_status()?.copy_to(&mut File::create(file)?)?;
        Ok(())
    }

    // --- [SNAPSHOTS] -------------------------------------------------------------------

    pub fn save_snapshot(&self, sandbox_id: &str, name: &str, exact: bool) -> Result<(), ProviderError> {
        self.request::<IgnoredAny>(Method::POST, &["saved-snapshots"], |request| request.json(&json!({ "sandboxId": sandbox_id, "name": name, "exact": exact }))).map(drop)
    }

    pub fn saved_snapshot(&self, name: &str) -> Result<Option<SavedSnapshot>, ProviderError> {
        found(self.request(Method::GET, &["saved-snapshots", name], |request| request.query(&[("include", "origin")]))).map(|reply| reply.map(|SnapshotReply { snapshot }| snapshot))
    }

    pub fn snapshot_file(&self, artifact: &str, path: &str) -> Result<Option<Response>, ProviderError> {
        found(self.send(Method::GET, &["snapshots", artifact, "files"], |request| request.query(&[("path", path)])))
    }

    pub fn delete_saved_snapshot(&self, name: &str) -> Result<bool, ProviderError> {
        found(self.request::<IgnoredAny>(Method::DELETE, &["saved-snapshots", name], identity)).map(|deleted| deleted.is_some())
    }

    fn request<T>(&self, method: Method, path: &[&str], prepared: impl FnOnce(RequestBuilder) -> RequestBuilder) -> Result<T, ProviderError>
    where T: DeserializeOwned {
        serde_json::from_slice(&self.send(method, path, prepared)?.bytes()?).map_err(ProviderError::from)
    }

    fn send(&self, method: Method, path: &[&str], prepared: impl FnOnce(RequestBuilder) -> RequestBuilder) -> Result<Response, ProviderError> {
        let mut url = self.endpoint.clone();
        url.path_segments_mut().map_err(|()| ErrorKind::InvalidRequest)?.pop_if_empty().extend(path);
        let response = prepared(self.client.request(method, url).bearer_auth(&self.key)).send()?;
        match response.status() {
            status if status.is_success() => Ok(response),
            status => {
                let retry_after = response.headers().get(RETRY_AFTER).and_then(|delay| delay.to_str().ok()?.parse().ok());
                Err(ProviderError::refused(status, retry_after, &response.bytes()?))
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn found<T>(answer: Result<T, ProviderError>) -> Result<Option<T>, ProviderError> {
    match answer {
        Err(error) if *error.kind() == ErrorKind::NotFound => Ok(None),
        answer => answer.map(Some),
    }
}
