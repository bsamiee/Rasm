use core::future::ready;
use core::iter;
use core::net::Ipv4Addr;
use core::time::Duration;
use std::io::{self, Write as _};

use bytes::{Buf as _, BufMut as _, BytesMut};
use criterion::Throughput;
use dap_types::messages::{Events, Message, Request, Response};
use dap_types::requests::{Attach, ConfigurationDone, Disconnect, Initialize, Request as _, SetBreakpoints, Threads};
use dap_types::{Breakpoint, Capabilities, SetBreakpointsArguments, SetBreakpointsResponse, Thread, ThreadsResponse};
use futures::{Stream, StreamExt as _, TryStreamExt as _, stream};
use itertools::Itertools as _;
use rasm_bench::{Case, Id, Refuse as _, Refused, Size, decoded, digest};
use rmcp::RoleClient;
use rmcp::model::{CallToolRequestParams, CallToolResult};
use rmcp::service::{ClientServiceExt as _, RunningService};
use rmcp::transport::TokioChildProcess;
use serde_json::{Value, json};
use tempfile::TempDir;
use tokio::net::TcpListener;
use tokio::sync::{Mutex, mpsc};
use tokio::time::timeout;
use tokio_util::codec::{Decoder, Encoder, Framed};
use tokio_util::task::AbortOnDropHandle;
use validated::Validated;

use super::{discovery, fixture, runtime, spoken, tool};

// --- [VALUES] --------------------------------------------------------------------------

const LENGTH: &str = "Content-Length:";
const SEPARATOR: &str = "\r\n\r\n";

const EDITS: u64 = 8;
const SOURCE: &str = "<bench-asset>";

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy)]
enum Edit {
    Add,
    Remove,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn bound(text: &str, delivered: &[u64], held: u64, line: u64, edit: Edit) -> Result<(), Refused> {
    let added = matches!(edit, Edit::Add);
    let expected = (1..=held).chain(added.then_some(line));
    let lines = delivered.iter().copied();
    Refused::unless(lines.clone().eq(expected.clone()) || lines.sorted_unstable().eq(expected), "adapter receives the held breakpoints and the active edit")?;
    let omitted = text.lines().next_back().and_then(|row| row.strip_prefix("more: ")).and_then(|tail| tail.split_whitespace().next());
    let hidden = omitted.map(str::parse::<usize>).transpose().or_refuse("answer budget reports the hidden row count")?.unwrap_or_default();
    let visible = text.lines().filter(|row| row.starts_with("breakpoint ") && row.ends_with(": bound")).count();
    Refused::equal(visible + hidden, delivered.len(), "answer accounts for all bound breakpoints")?;
    let shown = text
        .lines()
        .filter_map(|row| row.strip_prefix("breakpoint ")?.strip_prefix(SOURCE)?.strip_prefix(':')?.split_once(':'))
        .map(|(position, _)| position.parse::<u64>().or_refuse("answer reports a breakpoint line"))
        .process_results(|mut positions| positions.any(|position| position == line))?;
    Refused::unless(shown == added || (added && hidden > 0), "answer displays the edit while in budget")
}

// --- [FIXTURES] ------------------------------------------------------------------------

// --- [ADAPTER]

#[derive(Default)]
struct Dap {
    scanned: usize,
    body: Option<usize>,
    encoded: Vec<u8>,
}

impl Decoder for Dap {
    type Item = Message;
    type Error = io::Error;

    fn decode(&mut self, src: &mut BytesMut) -> io::Result<Option<Message>> {
        self.body = match self.body {
            Some(length) => Some(length),
            None => match memchr::memmem::find(&src[self.scanned..], SEPARATOR.as_bytes()) {
                Some(offset) => {
                    let end = self.scanned + offset;
                    let header = str::from_utf8(&src[..end]).map_err(io::Error::other)?;
                    let length = header.lines().find_map(|line| line.strip_prefix(LENGTH)).ok_or(io::ErrorKind::InvalidData)?.trim().parse::<usize>().map_err(io::Error::other)?;
                    src.advance(end + SEPARATOR.len());
                    self.scanned = 0;
                    Some(length)
                }
                None => {
                    self.scanned = src.len().saturating_sub(SEPARATOR.len() - 1);
                    None
                }
            },
        };
        self.body.take_if(|length| *length <= src.len()).map(|length| decoded(&src.split_to(length), "DAP message decodes").map_err(io::Error::other)).transpose()
    }

    fn decode_eof(&mut self, buf: &mut BytesMut) -> io::Result<Option<Message>> {
        match self.decode(buf)? {
            None if self.body.is_some() || !buf.is_empty() => Err(io::ErrorKind::UnexpectedEof.into()),
            frame => Ok(frame),
        }
    }
}

impl Encoder<Message> for Dap {
    type Error = io::Error;

    fn encode(&mut self, item: Message, dst: &mut BytesMut) -> io::Result<()> {
        self.encoded.clear();
        serde_json::to_writer(&mut self.encoded, &item)?;
        let mut frame = dst.writer();
        write!(frame, "{LENGTH} {}{SEPARATOR}", self.encoded.len())?;
        frame.write_all(&self.encoded)
    }
}

fn respond(request: Request, notices: &mpsc::UnboundedSender<Vec<u64>>) -> io::Result<impl Stream<Item = io::Result<Message>> + use<>> {
    let (body, initialized) = match request.command.as_str() {
        Initialize::COMMAND => Ok((Some(serde_json::to_value(Capabilities { supports_configuration_done_request: Some(true), ..Capabilities::default() })?), None)),
        SetBreakpoints::COMMAND => {
            let arguments = request.arguments.unwrap_or(Value::Null);
            let placed = serde_path_to_error::deserialize::<_, SetBreakpointsArguments>(arguments).map_err(io::Error::other)?.breakpoints.unwrap_or_default();
            let lines = placed.iter().map(|point| point.line).collect::<Vec<_>>();
            let breakpoints = lines.iter().map(|&line| Breakpoint {
                id: Some(line),
                verified: true,
                message: None,
                source: None,
                line: Some(line),
                column: None,
                end_line: None,
                end_column: None,
                instruction_reference: None,
                offset: None,
                reason: None,
            });
            let body = serde_json::to_value(SetBreakpointsResponse { breakpoints: breakpoints.collect() })?;
            notices.send(lines).map_err(io::Error::other)?;
            Ok((Some(body), None))
        }
        Threads::COMMAND => Ok((Some(serde_json::to_value(ThreadsResponse { threads: vec![Thread { id: 1, name: "main".to_owned() }] })?), None)),
        Attach::COMMAND => Ok((None, Some(Message::Event(Box::new(Events::Initialized(None)))))),
        ConfigurationDone::COMMAND | Disconnect::COMMAND => Ok((None, None)),
        other => Err(io::Error::new(io::ErrorKind::Unsupported, other.to_owned())),
    }?;
    let response = Message::Response(Response { seq: request.seq, request_seq: request.seq, success: true, command: request.command, body, message: None });
    Ok(stream::iter(iter::once(response).chain(initialized).map(Ok)))
}

// --- [BREAKPOINT_SESSIONS]

struct Debugging {
    client: RunningService<RoleClient, ()>,
    held: u64,
    edits: Vec<(Edit, u64, CallToolRequestParams)>,
    observed: Mutex<mpsc::UnboundedReceiver<Vec<u64>>>,
    _adapter: AbortOnDropHandle<io::Result<()>>,
    _folder: TempDir,
}

impl Debugging {
    async fn new(held: u64) -> Result<Self, Refused> {
        let folder = TempDir::new_in(env!("CARGO_TARGET_TMPDIR")).or_refuse("create debugger fixture directory")?;
        let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await.or_refuse("bind adapter socket")?;
        let address = listener.local_addr().or_refuse("read adapter socket address")?;
        let mut command = fixture(env!("CARGO_BIN_FILE_DERANG"), &folder).or_refuse("configure derang fixture")?;
        command.arg("--folder").arg(folder.path());
        let agent = TokioChildProcess::new(command).or_refuse("start derang fixture")?;
        let client = Box::pin(().serve_with_lifecycle(agent, discovery())).await.or_refuse("connect to derang")?;
        let attaching = tool("session", rmcp::object!({"action": "attach", "language": "python", "address": address}));
        let (notices, mut observed) = mpsc::unbounded_channel();
        let spawn_adapter = async {
            let (socket, _) = timeout(Duration::from_secs(15), listener.accept()).await.or_refuse("adapter connects within deadline")?.or_refuse("accept adapter connection")?;
            let (write, read) = Framed::new(socket, Dap::default()).split();
            let serving = read
                .try_filter_map(move |message| {
                    ready(match message {
                        Message::Request(request) => respond(request, &notices).map(Some),
                        Message::Event(_) | Message::Response(_) => Ok(None),
                    })
                })
                .try_flatten()
                .forward(write);
            Ok::<_, Refused>(AbortOnDropHandle::new(tokio::spawn(serving)))
        };
        let attach = async {
            let attached = client.peer().call_tool(attaching).await.or_refuse("derang attaches")?;
            Refused::unless(attached.is_error != Some(true), "attach succeeds")?;
            Ok::<_, Refused>(attached)
        };
        let (reply, serving) = tokio::join!(attach, spawn_adapter);
        let (attached, adapter) = Validated::from(reply).map2(Validated::from(serving), |result, handle| (result, handle)).ok().map_err(Refused::joining("attach debugger"))?;
        let session = spoken(&attached)?.lines().find_map(|row| row.strip_prefix("session: ")).and_then(|row| row.split([',', ' ']).next()).or_refuse("attach answers a session id")?;
        let edit = |change, points: Vec<Value>| {
            let arguments = match change {
                Edit::Add => rmcp::object!({"session": session, "add": points}),
                Edit::Remove => rmcp::object!({"session": session, "remove": points}),
            };
            tool("breakpoints", arguments)
        };
        let location = |line| json!({"file": SOURCE, "line": line});
        let seeding = edit(Edit::Add, (1..=held).map(location).collect());
        let seeded = client.peer().call_tool(seeding).await.or_refuse("initial breakpoints answered")?;
        bound(spoken(&seeded)?, &observed.try_recv().or_refuse("adapter receives initial breakpoints")?, held, held + 1, Edit::Remove)?;
        let edits = (held + 1..=held + EDITS / 2).flat_map(|line| [Edit::Add, Edit::Remove].map(|change| (change, line, edit(change, vec![location(line)])))).collect();
        Ok(Self { client, held, edits, observed: Mutex::new(observed), _adapter: adapter, _folder: folder })
    }
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

pub(super) fn cases() -> impl Iterator<Item = Case> {
    Case::awaited_per_call(
        runtime,
        [10, 1_000],
        |held| (Id::new("breakpoint-edit", "default", Size::new(held, "breakpoints")), Throughput::Elements(EDITS)),
        Debugging::new,
        |session| session.edits.iter().map(|(_, _, request)| request.clone()).collect::<Vec<_>>(),
        async |session: &Debugging, edits| {
            let mut observed = session.observed.lock().await;
            let observed = &mut *observed;
            let answers = stream::iter(edits)
                .then(|edit| session.client.peer().call_tool(edit))
                .map_err(|source| Refused::from(format!("breakpoint edit response: {source}")))
                .and_then(|answered| ready(observed.try_recv().or_refuse("one adapter request per edit").map(|placed| (answered, placed))))
                .try_collect::<Vec<_>>()
                .await?;
            Refused::unless(observed.is_empty(), "adapter sends no additional breakpoint edits")?;
            Ok(answers)
        },
        |session, outcome: &Result<Vec<(CallToolResult, Vec<u64>)>, Refused>| {
            let answers = outcome.as_ref().or_refuse("breakpoint edits answered")?;
            Refused::equal(answers.len(), session.edits.len(), "one answer per edit")?;
            let confirmed = iter::zip(&session.edits, answers).map(|(&(edit, line, _), (result, delivered))| {
                Refused::unless(result.is_error != Some(true), "edit answered without error")?;
                bound(spoken(result)?, delivered, session.held, line, edit).map(|()| [line, u64::from(matches!(edit, Edit::Add))].map(u64::to_le_bytes))
            });
            confirmed.process_results(|edits| digest(edits.flatten()))
        },
    )
}
