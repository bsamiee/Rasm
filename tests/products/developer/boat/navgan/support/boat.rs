use std::collections::BTreeMap;
use std::io;
use std::net::TcpListener;
use std::path::PathBuf;
use std::sync::Arc;
use std::sync::nonpoison::{Mutex, MutexGuard};

use jiff::{SignedDuration, Timestamp};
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
    fn respond(&mut self, request: &Request) -> ResponseTemplate {
        let scripted = self.rule.as_ref().and_then(|rule| rule(request));
        let response = scripted.unwrap_or_else(|| self.answer(request));
        self.requests.push(request.clone());
        response
    }

    fn answer(&mut self, request: &Request) -> ResponseTemplate {
        let parts: Vec<_> = request.url.path_segments().into_iter().flatten().collect();
        let body: Value = request.body_json().unwrap_or_default();
        let operation = || json!({ "operation": { "id": "bdop_1", "status": "completed" } });
        let missing = || refused(404, "not_found");
        let file = |path: &[&str]| self.disk.join(path.join("/").trim_start_matches("home/user/"));
        match (request.method.as_str(), parts.as_slice()) {
            ("GET", ["limits"]) => ResponseTemplate::new(200).set_body_json(json!({
                "activeSandboxes": self.sandboxes.len(),
                "maxActiveSandboxes": 20,
                "starts": {"day": {"limit": 30, "used": 1, "remaining": 29}}
            })),
            ("GET", ["sandboxes"]) => ResponseTemplate::new(200).set_body_json(json!({ "sandboxes": self.sandboxes.values().collect::<Vec<_>>() })),
            ("GET", ["deletion-operations", _]) => ResponseTemplate::new(200).set_body_json(operation()),
            ("POST", ["sandboxes"]) => {
                let count = self.requests.iter().filter(|made| made.method.as_str() == "POST" && made.url.path() == "/sandboxes").count();
                let id = match count {
                    0 => ID.to_owned(),
                    _ => format!("bx_{count}"),
                };
                let sandbox = json!({
                    "id": id, "name": body["name"], "labels": body["labels"], "type": body["type"],
                    "state": "idle", "hydrated": !self.restoring, "archiveAfter": archive_after(&body),
                });
                self.sandboxes.insert(id, sandbox.clone());
                ResponseTemplate::new(202).set_body_json(json!({ "status": "provisioning", "sandbox": sandbox }))
            }
            ("GET", ["download", SECRET, path @ ..]) => fs_err::read(file(path)).map_or_else(|_| missing(), |bytes| ResponseTemplate::new(200).set_body_bytes(bytes)),
            ("PUT", ["upload", SECRET, path @ ..]) => write(&file(path), &request.body).map_or_else(|error| refused(500, &error.to_string()), |()| ResponseTemplate::new(200)),
            ("DELETE", ["sandboxes", id]) => self.sandboxes.remove(*id).map_or_else(missing, |_| ResponseTemplate::new(202).set_body_json(operation())),
            (method, ["sandboxes", id, action @ ..]) => self.sandboxes.get_mut(*id).map_or_else(missing, |sandbox| match (method, action) {
                ("GET", []) => ResponseTemplate::new(200).set_body_json(json!({ "sandbox": sandbox })),
                ("PATCH", []) => {
                    body.get("ttlSeconds").into_iter().for_each(|_| sandbox["archiveAfter"] = archive_after(&body));
                    ResponseTemplate::new(200).set_body_json(json!({ "sandbox": sandbox }))
                }
                ("POST", ["sshkey"]) => ResponseTemplate::new(200).set_body_json(json!({ "sshUser": "user", "sshEndpoint": "203.0.113.10:22001" })),
                ("POST", ["files", action]) => {
                    let route = action.trim_end_matches("-url");
                    let path = body["path"].as_str().unwrap_or_default();
                    ResponseTemplate::new(200).set_body_json(json!({ "url": format!("{}/{route}/{SECRET}{path}", self.url) }))
                }
                _ => missing(),
            }),
            _ => missing(),
        }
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
            let served = Arc::clone(&world);
            Mock::given(|_: &Request| true).respond_with(move |request: &Request| served.lock().respond(request)).mount(&server).await;
            Self { url, world, _server: server }
        }))
    }

    pub(crate) fn world(&self) -> MutexGuard<'_, World> { self.world.lock() }

    pub(crate) fn rule(&self, rule: impl Fn(&Request) -> Option<ResponseTemplate> + Send + 'static) { self.world().rule = Some(Box::new(rule)); }

    pub(crate) fn restoring(&self) { self.world().restoring = true; }
}

// --- [OPERATIONS] -----------------------------------------------------------------------

fn refused(status: u16, code: &str) -> ResponseTemplate { ResponseTemplate::new(status).set_body_json(json!({ "ok": false, "code": code, "status": status })) }

fn archive_after(body: &Value) -> Option<String> { body["ttlSeconds"].as_i64().map(|ttl| (Timestamp::now() + SignedDuration::from_secs(ttl)).to_string()) }
