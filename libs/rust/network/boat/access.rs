use core::iter;
use core::net::{IpAddr, SocketAddr};
use core::time::Duration;
use std::io::{self, Write};
use std::path::Path;

use fs_err::File;
use http::Method;
use jiff::Timestamp;
use rasm_files::Publication;
use reqwest::blocking::{Body, RequestBuilder};
use serde::{Deserialize, Serialize};
use serde_json::json;
use url::Url;

use crate::client::{reply, send};
use crate::{ErrorKind, ProviderError, SandboxClient, payload};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Serialize, Deserialize)]
pub struct HostedPort {
    pub port: u16,
    pub url: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize, strum::IntoStaticStr)]
#[strum(serialize_all = "kebab-case", suffix = "-url")]
pub enum FileDirection {
    #[serde(rename = "PUT")]
    Upload,
    #[serde(rename = "GET")]
    Download,
}

impl FileDirection {
    #[must_use]
    pub const fn method(self) -> Method {
        match self {
            Self::Upload => Method::PUT,
            Self::Download => Method::GET,
        }
    }
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SignedFileUrl {
    pub url: Url,
    pub method: Option<FileDirection>,
    pub path: Option<String>,
    pub expires_at: Option<Timestamp>,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

impl SandboxClient {
    pub fn authorize_ssh_key(&self, public_key: &str) -> Result<(SocketAddr, String), ProviderError> {
        #[derive(Deserialize)]
        #[serde(rename_all = "camelCase")]
        struct Authorization {
            machine_ip: Option<IpAddr>,
            ssh_endpoint: Option<SocketAddr>,
            ssh_user: String,
        }
        let Authorization { machine_ip, ssh_endpoint, ssh_user } = reply(self.request(Method::POST, &["sshkey"])?.json(&json!({ "key": public_key })))?;
        let address = ssh_endpoint.or_else(|| machine_ip.map(|ip| SocketAddr::new(ip, 22))).ok_or(ErrorKind::InvalidResponse)?;
        Ok((address, ssh_user))
    }

    pub fn desktop_link(&self) -> Result<String, ProviderError> { reply(self.request(Method::POST, &["desktop"])?.json(&json!({}))).map(payload!(desktop_url)) }

    pub fn host_port(&self, port: u16, localhost: bool) -> Result<HostedPort, ProviderError> {
        #[derive(Serialize)]
        struct Hosting {
            port: u16,
            #[serde(skip_serializing_if = "core::ops::Not::not")]
            localhost: bool,
        }
        reply(self.request(Method::POST, &["host"])?.json(&Hosting { port, localhost }))
    }

    pub fn signed_file_url(&self, direction: FileDirection, path: &str, lifetime: Option<Duration>) -> Result<SignedFileUrl, ProviderError> {
        #[derive(Serialize)]
        #[serde(rename_all = "camelCase")]
        struct FileRequest<'path> {
            path: &'path str,
            #[serde(skip_serializing_if = "Option::is_none")]
            ttl_seconds: Option<u64>,
        }
        reply(self.request(Method::POST, &["files", direction.into()])?.json(&FileRequest { path, ttl_seconds: lifetime.as_ref().map(Duration::as_secs) }))
    }

    pub fn upload(&self, path: &str, body: Body, timeout: Duration) -> Result<(), ProviderError> { send(self.transfer(FileDirection::Upload, path)?.timeout(timeout).body(body)).map(drop) }

    pub fn upload_file(&self, remote_path: &str, file: &Path, timeout: impl FnOnce(u64) -> Duration) -> Result<(), ProviderError> {
        let file = File::open(file)?;
        let bytes = file.metadata()?.len();
        self.upload(remote_path, Body::sized(file, bytes), timeout(bytes))
    }

    pub fn download(&self, remote_path: &str, target: &mut dyn Write) -> Result<u64, ProviderError> {
        io::copy(&mut send(self.transfer(FileDirection::Download, remote_path)?)?, target).map_err(ProviderError::from)
    }

    pub fn download_file(&self, remote_path: &str, file: &Path) -> Result<(), ProviderError> {
        let mut response = send(self.transfer(FileDirection::Download, remote_path)?)?;
        Publication::Replace.write_with(file, |target| io::copy(&mut response, target).map(drop)).map_err(ProviderError::from)
    }

    pub(super) fn request(&self, method: Method, path: &[&str]) -> Result<RequestBuilder, ProviderError> {
        self.client.request(method, iter::chain(["sandboxes", self.id.as_str()], path.iter().copied()))
    }

    fn transfer(&self, direction: FileDirection, path: &str) -> Result<RequestBuilder, ProviderError> {
        let url = self.signed_file_url(direction, path, None)?.url;
        Ok(self.client.http.request(direction.method(), url))
    }
}
