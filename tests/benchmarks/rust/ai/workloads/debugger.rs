use core::net::Ipv4Addr;
use core::time::Duration;
use std::io;
use std::path::Path;
use std::process::Stdio;

use rasm_bench::assert_digest;
use rmcp::model::ProtocolVersion;
use serde::Deserialize;
use serde::de::DeserializeOwned;
use serde_json::{Value, json};
use tokio::io::{AsyncBufReadExt as _, AsyncReadExt as _, AsyncWriteExt as _, BufReader, Lines};
use tokio::net::{TcpListener, TcpStream};
use tokio::process::{Child, ChildStdin, ChildStdout, Command};
use tokio::time;
use tokio_util::task::AbortOnDropHandle;
use xxhash_rust::xxh3::{Xxh3, xxh3_64};

use super::{Outcome, RpcMessage, TRAFFIC_TIMEOUT, decode, require, settled};

// --- [CONSTANTS] ------------------------------------------------------------------------

const FIRST_KEY: usize = 1000;

// --- [TYPES] ----------------------------------------------------------------------------

#[derive(Clone, Copy, Debug)]
enum Request {
    Breakpoint,
    Frame,
    Variable,
}

impl Request {
    fn of(index: usize) -> Self {
        match index % 3 {
            0 => Self::Breakpoint,
            1 => Self::Frame,
            _ => Self::Variable,
        }
    }

    fn asked(self, session: &str, index: usize) -> (&'static str, Value, String) {
        const SOURCE: &str = "<bench-asset>";
        let key = FIRST_KEY + index;
        match self {
            Self::Breakpoint => {
                let previous = index.checked_sub(3).map(|previous| format!("{SOURCE}:{}", FIRST_KEY + previous));
                ("breakpoints", json!({"session": session, "add": [{"file": SOURCE, "line": key}], "remove": previous.into_iter().collect::<Vec<_>>() }), format!("breakpoint {SOURCE}:{key}: bound"))
            }
            Self::Frame => ("read", json!({"session": session, "of": "frames", "thread": 1, "start": key, "count": 1}), format!("frame {key}: bench_frame_{key}")),
            Self::Variable => ("read", json!({"session": session, "of": "value", "reference": key}), format!("value synthetic: bench_value_{key}")),
        }
    }
}

#[derive(Clone, Copy, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase")]
enum DapMessageKind {
    Request,
}

#[derive(Clone, Copy, Deserialize)]
#[serde(rename_all = "camelCase")]
enum DapCommand {
    Initialize,
    Attach,
    ConfigurationDone,
    Disconnect,
    Threads,
    Scopes,
    Continue,
    StackTrace,
    Variables,
    SetBreakpoints,
}

impl DapCommand {
    const fn name(self) -> &'static str {
        match self {
            Self::Initialize => "initialize",
            Self::Attach => "attach",
            Self::ConfigurationDone => "configurationDone",
            Self::Disconnect => "disconnect",
            Self::Threads => "threads",
            Self::Scopes => "scopes",
            Self::Continue => "continue",
            Self::StackTrace => "stackTrace",
            Self::Variables => "variables",
            Self::SetBreakpoints => "setBreakpoints",
        }
    }
}

// --- [MODELS] ---------------------------------------------------------------------------

#[derive(Deserialize)]
struct InitializeResult {
    #[serde(rename = "protocolVersion")]
    protocol_version: String,
}

#[derive(Deserialize)]
struct TextContent {
    text: String,
}

#[derive(Deserialize)]
struct ToolResult {
    #[serde(rename = "isError", default)]
    is_error: bool,
    #[serde(default)]
    content: Vec<TextContent>,
}

#[derive(Deserialize)]
struct DapBreakpoint {
    line: u64,
}

#[derive(Default, Deserialize)]
#[serde(rename_all = "camelCase")]
struct DapArguments {
    #[serde(default)]
    start_frame: u64,
    variables_reference: Option<u64>,
    breakpoints: Option<Vec<DapBreakpoint>>,
}

#[derive(Deserialize)]
struct DapRequest {
    seq: u64,
    #[serde(rename = "type")]
    kind: DapMessageKind,
    command: DapCommand,
    arguments: Option<DapArguments>,
}

// --- [SERVICES] -------------------------------------------------------------------------

struct Agent {
    process: Child,
    stdin: ChildStdin,
    stdout: Lines<BufReader<ChildStdout>>,
}

impl Agent {
    fn start(folder: &Path) -> Outcome<Self> {
        let mut process = Command::new(env!("CARGO_BIN_FILE_DERANG"))
            .arg("--folder")
            .arg(folder)
            .args(["--log-target", "file", "--output-dir"])
            .arg(folder)
            .env("HOME", folder)
            .current_dir(folder)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .kill_on_drop(true)
            .spawn()?;
        let stdin = process.stdin.take().ok_or_else(|| io::Error::other("derang stdin unavailable"))?;
        let stdout = process.stdout.take().ok_or_else(|| io::Error::other("derang stdout unavailable"))?;
        Ok(Self { process, stdin, stdout: BufReader::new(stdout).lines() })
    }

    async fn send(&mut self, message: Value) -> Outcome<()> {
        let encoded = serde_json::to_vec(&message)?;
        self.stdin.write_all(&encoded).await?;
        self.stdin.write_all(b"\n").await?;
        self.stdin.flush().await?;
        Ok(())
    }

    async fn ask<T>(&mut self, id: usize, method: &str, params: Value) -> Outcome<T>
    where T: DeserializeOwned {
        self.send(json!({"jsonrpc": "2.0", "id": id, "method": method, "params": params})).await?;
        loop {
            let line = self.stdout.next_line().await?.ok_or_else(|| io::Error::other("derang ended before replying"))?;
            let answered: RpcMessage<T> = decode(line.as_bytes())?;
            if answered.id.is_none() {
                continue;
            }
            require(answered.jsonrpc == "2.0" && answered.id == Some(id) && answered.error.is_none(), || format!("derang request {id} returned an invalid response"))?;
            return answered.result.ok_or_else(|| io::Error::other(format!("derang request {id} returned no result")).into());
        }
    }

    async fn open(&mut self) -> Outcome<()> {
        let version = ProtocolVersion::LATEST_WITH_INITIALIZE;
        let answer: InitializeResult = self.ask(0, "initialize", json!({"protocolVersion": version, "capabilities": {}, "clientInfo": {"name": "bench-driver", "version": "1"}})).await?;
        require(answer.protocol_version == version.as_str(), || "derang negotiated a different protocol version")?;
        self.send(json!({"jsonrpc": "2.0", "method": "notifications/initialized"})).await
    }

    async fn tool(&mut self, id: usize, name: &str, arguments: Value) -> Outcome<String> {
        let answered: ToolResult = self.ask(id, "tools/call", json!({"name": name, "arguments": arguments})).await?;
        require(!answered.is_error, || format!("{name} returned an error"))?;
        answered.content.into_iter().next().map(|item| item.text).ok_or_else(|| io::Error::other("derang tool did not return text").into())
    }

    async fn finish(self) -> Outcome<()> {
        let Self { mut process, stdin, stdout } = self;
        drop(stdin);
        drop(stdout);
        let status = match time::timeout(Duration::from_secs(15), process.wait()).await {
            Ok(status) => status?,
            Err(elapsed) => {
                process.kill().await?;
                return Err(elapsed.into());
            }
        };
        require(status.success(), || format!("derang exited with {status}"))
    }
}

// --- [OPERATIONS] -----------------------------------------------------------------------

pub(crate) fn expected(calls: usize) -> u64 {
    let mut transcript = Xxh3::new();
    for index in 0..calls {
        let (_, _, marker) = Request::of(index).asked("", index);
        transcript.update(&(index + 2).to_le_bytes());
        transcript.update(marker.as_bytes());
    }
    transcript.digest()
}

pub(crate) async fn run(scratch: &Path, calls: usize) -> Outcome<u64> {
    let folder = tempfile::tempdir_in(scratch)?;
    let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await?;
    let address = listener.local_addr()?;
    let adapter = AbortOnDropHandle::new(tokio::spawn(mock(listener, calls)));
    let mut agent = Agent::start(folder.path())?;
    let result = time::timeout(TRAFFIC_TIMEOUT, async {
        agent.open().await?;
        let response = agent.tool(1, "session", json!({"action": "attach", "language": "python", "address": address.to_string(), "wait_seconds": 2})).await?;
        let session = response
            .lines()
            .find_map(|line| line.strip_prefix("session: "))
            .and_then(|line| line.split([',', ' ']).next())
            .ok_or_else(|| io::Error::other("derang returned no mock session ID"))?
            .to_owned();
        require(response.contains("state: stopped"), || format!("mock adapter did not stop: {response}"))?;
        let mut transcript = Xxh3::new();
        for index in 0..calls {
            let id = index + 2;
            let (tool, arguments, expected) = Request::of(index).asked(&session, index);
            let answer = agent.tool(id, tool, arguments).await?;
            let marker = answer.lines().find(|line| line.trim() == expected).ok_or_else(|| io::Error::other(format!("request {id} missing {expected}: {answer}")))?;
            assert_digest(xxh3_64(expected.as_bytes()), xxh3_64(marker.trim().as_bytes()))?;
            transcript.update(&id.to_le_bytes());
            transcript.update(marker.trim().as_bytes());
        }
        let detached = agent.tool(calls + 2, "session", json!({"action": "detach", "session": session})).await?;
        require(detached.contains("detached"), || "derang did not detach the mock session")?;
        Outcome::Ok(transcript.digest())
    })
    .await;
    let stopped = agent.finish().await;
    let transcript = settled(result, stopped)?;
    let served = time::timeout(Duration::from_secs(15), adapter).await???;
    let keys = Vec::from_fn(calls, |index| FIRST_KEY + index);
    require(served == keys, || "DAP adapter observed dropped, reordered, duplicated, or misrouted requests")?;
    Ok(transcript)
}

async fn mock(listener: TcpListener, calls: usize) -> Outcome<Vec<usize>> {
    let receive = async |wire: &mut BufReader<TcpStream>| -> Outcome<DapRequest> {
        let mut line = String::new();
        require(wire.read_line(&mut line).await? > 0, || "mock adapter connection ended early")?;
        let length = line.trim().strip_prefix("Content-Length:").ok_or_else(|| io::Error::other("DAP frame missing length"))?.trim().parse::<usize>()?;
        require(length <= 1024 * 1024, || "unexpectedly large synthetic DAP frame")?;
        line.clear();
        wire.read_line(&mut line).await?;
        require(line == "\r\n", || "DAP frame missing header terminator")?;
        let mut body = vec![0; length];
        wire.read_exact(&mut body).await?;
        decode(&body)
    };
    let write = async |wire: &mut BufReader<TcpStream>, message: Value| -> Outcome<()> {
        let body = serde_json::to_vec(&message)?;
        let mut frame = format!("Content-Length: {}\r\n\r\n", body.len()).into_bytes();
        frame.extend_from_slice(&body);
        wire.write_all(&frame).await?;
        wire.flush().await?;
        Ok(())
    };
    let (socket, _) = listener.accept().await?;
    socket.set_nodelay(true)?;
    let mut wire = BufReader::new(socket);
    let mut sequence = 0_u64;
    let mut keys = Vec::new();
    loop {
        let asked = receive(&mut wire).await?;
        let request = asked.seq;
        require(asked.kind == DapMessageKind::Request && request == sequence + 1, || "DAP request sequence discontinuity")?;
        sequence = request;
        let args = asked.arguments.unwrap_or_default();
        let body = match asked.command {
            DapCommand::Initialize => {
                json!({"supportsConfigurationDoneRequest": true, "supportsDelayedStackTraceLoading": true, "supportsVariablePaging": true})
            }
            DapCommand::Attach | DapCommand::ConfigurationDone | DapCommand::Disconnect => json!({}),
            DapCommand::Threads => json!({"threads": [{"id": 1, "name": "synthetic-thread"}]}),
            DapCommand::Scopes => {
                json!({"scopes": [{"name": "Locals", "presentationHint": "locals", "variablesReference": 1, "expensive": false}]})
            }
            DapCommand::Continue => json!({"allThreadsContinued": true}),
            DapCommand::StackTrace => {
                let key = args.start_frame;
                if key >= FIRST_KEY as u64 {
                    keys.push(usize::try_from(key)?);
                }
                json!({"stackFrames": [{"id": 1, "name": format!("bench_frame_{key}"), "line": 0, "column": 0}], "totalFrames": FIRST_KEY + calls})
            }
            DapCommand::Variables => {
                let key = args.variables_reference.ok_or_else(|| io::Error::other("no variable reference"))?;
                if key == 1 {
                    let references = (2..calls)
                        .step_by(3)
                        .map(|index| FIRST_KEY + index)
                        .map(|reference| json!({"name": format!("asset_{reference}"), "value": "synthetic module", "variablesReference": reference, "indexedVariables": 1}))
                        .collect::<Vec<_>>();
                    json!({"variables": references})
                } else {
                    keys.push(usize::try_from(key)?);
                    json!({"variables": [{"name": "synthetic", "value": format!("bench_value_{key}"), "variablesReference": 0}]})
                }
            }
            DapCommand::SetBreakpoints => {
                let points = args.breakpoints.ok_or_else(|| io::Error::other("no breakpoint list"))?;
                let bound = points
                    .into_iter()
                    .map(|point| {
                        keys.push(usize::try_from(point.line)?);
                        Ok(json!({"id": point.line, "verified": true, "line": point.line}))
                    })
                    .collect::<Outcome<Vec<_>>>()?;
                json!({"breakpoints": bound})
            }
        };
        write(&mut wire, json!({"seq": sequence * 2, "type": "response", "request_seq": request, "success": true, "command": asked.command.name(), "body": body})).await?;
        match asked.command {
            DapCommand::Attach => write(&mut wire, json!({"seq": sequence * 2 + 1, "type": "event", "event": "initialized", "body": null})).await?,
            DapCommand::ConfigurationDone =>
                write(&mut wire, json!({"seq": sequence * 2 + 1, "type": "event", "event": "stopped", "body": {"reason": "entry", "threadId": 1, "allThreadsStopped": true}})).await?,
            DapCommand::Disconnect => return Ok(keys),
            DapCommand::Initialize | DapCommand::Threads | DapCommand::Scopes | DapCommand::Continue | DapCommand::StackTrace | DapCommand::Variables | DapCommand::SetBreakpoints => {}
        }
    }
}
