use core::fmt::Display;
use std::collections::BTreeMap;
use std::io;
use std::net::TcpListener;
use std::path::PathBuf;
use std::sync::Arc;
use std::sync::nonpoison::{Mutex, MutexGuard};

use jiff::{SignedDuration, Timestamp};
use serde::Deserialize;
use serde_json::{Value, json};
use tokio::runtime::Builder;
use wiremock::{Mock, MockServer, Request, ResponseTemplate};

use super::write;

// --- [VALUES] ---------------------------------------------------------------------------

pub(crate) const ID: &str = "bx_23456789";
pub(crate) const SECRET: &str = "test-download-ticket";

// --- [TYPES] ----------------------------------------------------------------------------

#[derive(Default)]
pub(crate) struct World {
    url: String,
    disk: PathBuf,
    restoring: bool,
    pub(crate) sandboxes: BTreeMap<String, Value>,
    pub(crate) requests: Vec<Request>,
    rule: Option<Box<dyn Fn(&Request) -> Option<ResponseTemplate> + Send>>,
}

impl World {
    pub(crate) fn creates(&self) -> impl Iterator<Item = &Request> { self.requests.iter().filter(|request| creates_sandbox(request)) }

    fn respond(&mut self, request: &Request) -> ResponseTemplate {
        let scripted = self.rule.as_ref().and_then(|rule| rule(request));
        let response = scripted.map_or_else(|| self.answer(request), Ok).unwrap_or_else(|error| refused(400, error));
        self.requests.push(request.clone());
        response
    }

    fn answer(&mut self, request: &Request) -> Result<ResponseTemplate, serde_json::Error> {
        #[derive(Deserialize)]
        struct Transfer {
            path: String,
        }

        let parts: Vec<_> = request.url.path_segments().into_iter().flatten().collect();
        let operation = || json!({ "operation": { "id": "bdop_1", "status": "completed" } });
        let missing = || refused(404, "not_found");
        let file = |id: &str, path: &[&str]| self.disk.join(id).join(path.join("/").trim_start_matches("home/user/"));
        Ok(match (request.method.as_str(), parts.as_slice()) {
            ("GET", ["limits"]) => ResponseTemplate::new(200).set_body_json(json!({
                "activeSandboxes": self.sandboxes.len(),
                "maxActiveSandboxes": 20,
                "starts": {"day": {"limit": 30, "used": 1, "remaining": 29}}
            })),
            ("GET", ["sandboxes"]) => ResponseTemplate::new(200).set_body_json(json!({ "sandboxes": self.sandboxes.values().collect::<Vec<_>>() })),
            ("GET", ["deletion-operations", _]) => ResponseTemplate::new(200).set_body_json(operation()),
            ("POST", ["sandboxes"]) => {
                let body = request.body_json::<Value>()?;
                let id = match self.creates().count() {
                    0 => ID.to_owned(),
                    count => format!("bx_{count}"),
                };
                let sandbox = json!({
                    "id": id, "name": body["name"], "labels": body["labels"], "type": body["type"],
                    "state": "idle", "hydrated": !self.restoring, "archiveAfter": archive_after(&body["ttlSeconds"]),
                });
                self.sandboxes.insert(id, sandbox.clone());
                ResponseTemplate::new(202).set_body_json(json!({ "status": "provisioning", "sandbox": sandbox }))
            }
            ("GET", ["download", SECRET, id, path @ ..]) => match fs_err::read(file(id, path)) {
                Ok(bytes) => ResponseTemplate::new(200).set_body_bytes(bytes),
                Err(error) if error.kind() == io::ErrorKind::NotFound => missing(),
                Err(error) => refused(500, error),
            },
            ("PUT", ["upload", SECRET, id, path @ ..]) => write(&file(id, path), &request.body).map_or_else(|error| refused(500, error), |()| ResponseTemplate::new(200)),
            ("DELETE", ["sandboxes", id]) => self.sandboxes.remove(*id).map_or_else(missing, |_| ResponseTemplate::new(202).set_body_json(operation())),
            ("GET", ["sandboxes", id]) if let Some(sandbox) = self.sandboxes.get(*id) => ResponseTemplate::new(200).set_body_json(json!({ "sandbox": sandbox })),
            ("PATCH", ["sandboxes", id]) if let Some(sandbox) = self.sandboxes.get_mut(*id) => {
                request.body_json::<Value>()?.get("ttlSeconds").into_iter().for_each(|ttl| sandbox["archiveAfter"] = archive_after(ttl));
                ResponseTemplate::new(200).set_body_json(json!({ "sandbox": sandbox }))
            }
            ("POST", ["sandboxes", id, "sshkey"]) if self.sandboxes.contains_key(*id) => ResponseTemplate::new(200).set_body_json(json!({ "sshUser": "user", "sshEndpoint": "203.0.113.10:22001" })),
            ("POST", ["sandboxes", id, "files", action]) if self.sandboxes.contains_key(*id) => {
                let route = action.trim_end_matches("-url");
                let Transfer { path } = request.body_json()?;
                ResponseTemplate::new(200).set_body_json(json!({ "url": format!("{}/{route}/{SECRET}/{id}{path}", self.url) }))
            }
            _ => missing(),
        })
    }
}

pub(crate) struct Boat {
    pub(crate) url: String,
    world: Arc<Mutex<World>>,
    _server: MockServer,
}

impl Boat {
    pub(super) fn new(disk: PathBuf) -> io::Result<Self> {
        let listener = TcpListener::bind(("127.0.0.1", 0))?;
        let runtime = Builder::new_current_thread().enable_time().build()?;
        Ok(runtime.block_on(async {
            let server = MockServer::builder().listener(listener).disable_request_recording().start().await;
            let url = server.uri();
            let world = Arc::new(Mutex::new(World { url: url.clone(), disk, ..World::default() }));
            let handler = world.clone();
            Mock::given(|_: &Request| true).respond_with(move |request: &Request| handler.lock().respond(request)).mount(&server).await;
            Self { url, world, _server: server }
        }))
    }

    pub(crate) fn world(&self) -> MutexGuard<'_, World> { self.world.lock() }

    pub(crate) fn rule(&self, rule: impl Fn(&Request) -> Option<ResponseTemplate> + Send + 'static) { self.world().rule = Some(Box::new(rule)); }

    pub(crate) fn restoring(&self) { self.world().restoring = true; }
}

// --- [OPERATIONS] -----------------------------------------------------------------------

pub(crate) fn creates_sandbox(request: &Request) -> bool { (request.method.as_str(), request.url.path()) == ("POST", "/sandboxes") }

fn refused(status: u16, code: impl Display) -> ResponseTemplate { ResponseTemplate::new(status).set_body_json(json!({ "ok": false, "code": code.to_string(), "status": status })) }

fn archive_after(ttl: &Value) -> Value { ttl.as_i64().map(|seconds| (Timestamp::now() + SignedDuration::from_secs(seconds)).to_string()).into() }
