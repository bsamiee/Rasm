use core::net::{Ipv4Addr, SocketAddr};
use core::time::Duration;
use std::io;
use std::path::Path;
use std::process::Stdio;

use rasm_bench::{Xxh3, assert_digest, digest};
use rmcp::model::ProtocolVersion;
use serde_json::{Value, json};
use tokio::io::{AsyncBufReadExt as _, AsyncReadExt as _, AsyncWriteExt as _, BufReader, Lines};
use tokio::net::{TcpListener, TcpStream};
use tokio::process::{Child, ChildStdin, ChildStdout, Command};
use tokio::time;
use tokio_util::task::AbortOnDropHandle;

use super::{Outcome, TRAFFIC_TIMEOUT, decode, require, settled};

// --- [CONSTANTS] ------------------------------------------------------------------------

const SOURCE: &str = "<bench-asset>";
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

    async fn ask(&mut self, id: usize, method: &str, params: Value) -> Outcome<Value> {
        self.send(json!({"jsonrpc": "2.0", "id": id, "method": method, "params": params})).await?;
        loop {
            let line = self.stdout.next_line().await?.ok_or_else(|| io::Error::other("derang ended before replying"))?;
            let answered: Value = decode(line.as_bytes())?;
            if answered.get("id").is_none() {
                continue;
            }
            require(answered["jsonrpc"] == "2.0" && answered["id"] == id && answered.get("error").is_none(), || format!("derang request {id} responded with {answered}"))?;
            return Ok(answered);
        }
    }

    async fn open(&mut self) -> Outcome<()> {
        let version = ProtocolVersion::LATEST_WITH_INITIALIZE;
        let answer = self.ask(0, "initialize", json!({"protocolVersion": version, "capabilities": {}, "clientInfo": {"name": "bench-driver", "version": "1"}})).await?;
        require(answer["result"]["protocolVersion"] == version.as_str(), || "derang negotiated a different protocol version")?;
        self.send(json!({"jsonrpc": "2.0", "method": "notifications/initialized"})).await
    }

    async fn tool(&mut self, id: usize, name: &str, arguments: Value) -> Outcome<String> {
        let answered = self.ask(id, "tools/call", json!({"name": name, "arguments": arguments})).await?;
        require(answered["result"]["isError"] != true, || format!("{name} returned {answered}"))?;
        answered["result"]["content"][0]["text"].as_str().map(str::to_owned).ok_or_else(|| io::Error::other("derang tool did not return text").into())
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
    let result = time::timeout(TRAFFIC_TIMEOUT, exercise(&mut agent, address, calls)).await;
    let stopped = agent.finish().await;
    let transcript = settled(result, stopped)?;
    let served = time::timeout(Duration::from_secs(15), adapter).await???;
    let keys = (0..calls).map(|index| FIRST_KEY + index).collect::<Vec<_>>();
    require(served == keys, || "DAP adapter observed dropped, reordered, duplicated, or misrouted requests")?;
    Ok(transcript)
}

async fn exercise(agent: &mut Agent, address: SocketAddr, calls: usize) -> Outcome<u64> {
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
        assert_digest(digest(expected.as_bytes()), digest(marker.trim().as_bytes()))?;
        transcript.update(&id.to_le_bytes());
        transcript.update(marker.trim().as_bytes());
    }
    let detached = agent.tool(calls + 2, "session", json!({"action": "detach", "session": session})).await?;
    require(detached.contains("detached"), || "derang did not detach the mock session")?;
    Ok(transcript.digest())
}

async fn mock(listener: TcpListener, calls: usize) -> Outcome<Vec<usize>> {
    let (socket, _) = listener.accept().await?;
    socket.set_nodelay(true)?;
    let mut wire = BufReader::new(socket);
    let mut sequence = 0_u64;
    let mut keys = Vec::new();
    loop {
        let asked = receive(&mut wire).await?;
        let request = asked["seq"].as_u64().ok_or_else(|| io::Error::other("missing DAP request sequence"))?;
        require(asked["type"] == "request" && request == sequence + 1, || "DAP request sequence discontinuity")?;
        sequence = request;
        let command = asked["command"].as_str().ok_or_else(|| io::Error::other("missing DAP command"))?;
        let args = &asked["arguments"];
        let body = match command {
            "initialize" => {
                json!({"supportsConfigurationDoneRequest": true, "supportsDelayedStackTraceLoading": true, "supportsVariablePaging": true})
            }
            "attach" | "configurationDone" | "disconnect" => json!({}),
            "threads" => json!({"threads": [{"id": 1, "name": "synthetic-thread"}]}),
            "scopes" => {
                json!({"scopes": [{"name": "Locals", "presentationHint": "locals", "variablesReference": 1, "expensive": false}]})
            }
            "continue" => json!({"allThreadsContinued": true}),
            "stackTrace" => {
                let key = args["startFrame"].as_u64().unwrap_or_default();
                if key >= FIRST_KEY as u64 {
                    keys.push(usize::try_from(key)?);
                }
                json!({"stackFrames": [{"id": 1, "name": format!("bench_frame_{key}"), "line": 0, "column": 0}], "totalFrames": FIRST_KEY + calls})
            }
            "variables" => {
                let key = args["variablesReference"].as_u64().ok_or_else(|| io::Error::other("no variable reference"))?;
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
            "setBreakpoints" => {
                let points = args["breakpoints"].as_array().ok_or_else(|| io::Error::other("no breakpoint list"))?;
                let bound = points
                    .iter()
                    .map(|point| {
                        let key = point["line"].as_u64().ok_or_else(|| io::Error::other("missing synthetic breakpoint line"))?;
                        keys.push(usize::try_from(key)?);
                        Ok::<_, Box<dyn core::error::Error + Send + Sync>>(json!({"id": key, "verified": true, "line": key}))
                    })
                    .collect::<Outcome<Vec<_>>>()?;
                json!({"breakpoints": bound})
            }
            other => {
                return Err(io::Error::other(format!("unexpected mock adapter request: {other}")).into());
            }
        };
        write(&mut wire, json!({"seq": sequence * 2, "type": "response", "request_seq": request, "success": true, "command": command, "body": body})).await?;
        match command {
            "attach" => write(&mut wire, json!({"seq": sequence * 2 + 1, "type": "event", "event": "initialized", "body": null})).await?,
            "configurationDone" =>
                write(&mut wire, json!({"seq": sequence * 2 + 1, "type": "event", "event": "stopped", "body": {"reason": "entry", "threadId": 1, "allThreadsStopped": true}})).await?,
            "disconnect" => return Ok(keys),
            _ => {}
        }
    }
}

async fn receive(wire: &mut BufReader<TcpStream>) -> Outcome<Value> {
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
}

async fn write(wire: &mut BufReader<TcpStream>, message: Value) -> Outcome<()> {
    let body = serde_json::to_vec(&message)?;
    let mut frame = format!("Content-Length: {}\r\n\r\n", body.len()).into_bytes();
    frame.extend_from_slice(&body);
    wire.write_all(&frame).await?;
    wire.flush().await?;
    Ok(())
}
