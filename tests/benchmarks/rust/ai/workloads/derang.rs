use core::iter;
use core::net::Ipv4Addr;
use core::ops::Range;
use std::io::{self, Write as _};
use std::process::Stdio;

use bytes::{Buf as _, BufMut as _, BytesMut};
use criterion::Throughput;
use dap_types::messages::{Events, Message, Response};
use dap_types::requests::{Attach, ConfigurationDone, Disconnect, Initialize, Request as _, SetBreakpoints, Threads};
use dap_types::{Breakpoint, Capabilities, SetBreakpointsArguments, SetBreakpointsResponse, SourceBreakpoint, Thread, ThreadsResponse};
use futures::StreamExt as _;
use itertools::Itertools as _;
use rasm_bench::{Case, Id, Refuse as _, Refused, Size, decoded, digest};
use rmcp::model::{CallToolResult, JsonObject};
use serde_json::{Value, json};
use tempfile::TempDir;
use tokio::io::Join;
use tokio::net::TcpListener;
use tokio::process::{Child, ChildStdin, ChildStdout};
use tokio::sync::{Mutex, mpsc};
use tokio_util::codec::{Decoder, Encoder, Framed, FramedRead, FramedWrite, LinesCodec};
use tokio_util::task::AbortOnDropHandle;

use super::{answer, ask, converse, fixture, runtime, spoken, tool_call};

// --- [CONSTANTS] -----------------------------------------------------------------------

const EDITS: u64 = 8;
const SOURCE: &str = "<bench-asset>";
const FIRST_EDIT: i64 = 3;
const LENGTH: &str = "Content-Length:";
const SEPARATOR: &str = "\r\n\r\n";

// --- [SERVICES] ------------------------------------------------------------------------

#[derive(Default)]
struct Dap {
    scanned: usize,
    body: Option<Range<usize>>,
}

impl Decoder for Dap {
    type Item = Message;
    type Error = io::Error;

    fn decode(&mut self, src: &mut BytesMut) -> io::Result<Option<Message>> {
        self.body = match self.body.take() {
            Some(body) => Some(body),
            None => match src[self.scanned..].array_windows::<{ SEPARATOR.len() }>().position(|window| window == SEPARATOR.as_bytes()) {
                Some(offset) => {
                    let header = self.scanned + offset;
                    let stated = str::from_utf8(&src[..header]).map_err(io::Error::other)?.lines().find_map(|line| line.strip_prefix(LENGTH));
                    let length = stated.or_refuse("DAP frame states its length").map_err(io::Error::other)?.trim().parse::<usize>().map_err(io::Error::other)?;
                    let start = header + SEPARATOR.len();
                    Some(start..start.checked_add(length).ok_or(io::ErrorKind::InvalidData)?)
                }
                None => {
                    self.scanned = src.len().saturating_sub(SEPARATOR.len() - 1);
                    None
                }
            },
        };
        self.body
            .take_if(|body| body.end <= src.len())
            .map(|body| {
                let message = decoded(&src[body.clone()], "DAP message decodes").map_err(io::Error::other);
                src.advance(body.end);
                self.scanned = 0;
                message
            })
            .transpose()
    }
}

struct Replies {
    notices: mpsc::UnboundedSender<Vec<SourceBreakpoint>>,
    encoded: Vec<u8> = Vec::new(),
}

impl Encoder<Message> for Replies {
    type Error = io::Error;

    fn encode(&mut self, item: Message, dst: &mut BytesMut) -> io::Result<()> {
        match item {
            Message::Request(request) => {
                let (body, initialized) = match request.command.as_str() {
                    Initialize::COMMAND => Ok((Some(serde_json::to_value(Capabilities { supports_configuration_done_request: Some(true), ..Capabilities::default() })?), None)),
                    SetBreakpoints::COMMAND => {
                        let placed = serde_path_to_error::deserialize::<_, SetBreakpointsArguments>(request.arguments.unwrap_or(Value::Null))
                            .or_refuse("DAP breakpoint arguments decode")
                            .map_err(io::Error::other)?
                            .breakpoints
                            .unwrap_or_default();
                        let breakpoints = placed.iter().map(|point| Breakpoint {
                            id: Some(point.line),
                            verified: true,
                            message: None,
                            source: None,
                            line: Some(point.line),
                            column: None,
                            end_line: None,
                            end_column: None,
                            instruction_reference: None,
                            offset: None,
                            reason: None,
                        });
                        let response = serde_json::to_value(SetBreakpointsResponse { breakpoints: breakpoints.collect() }).or_refuse("DAP breakpoint reply encodes").map_err(io::Error::other)?;
                        self.notices.send(placed).or_refuse("benchmark receives breakpoint changes").map_err(io::Error::other)?;
                        Ok((Some(response), None))
                    }
                    Threads::COMMAND => Ok((Some(serde_json::to_value(ThreadsResponse { threads: vec![Thread { id: 1, name: "main".to_owned() }] })?), None)),
                    Attach::COMMAND => Ok((None, Some(Message::Event(Box::new(Events::Initialized(None)))))),
                    ConfigurationDone::COMMAND | Disconnect::COMMAND => Ok((None, None)),
                    other => Err(io::Error::new(io::ErrorKind::Unsupported, other.to_owned())),
                }?;
                let response = Message::Response(Response { seq: request.seq, request_seq: request.seq, success: true, command: request.command, body, message: None });
                let mut frames = dst.writer();
                iter::once(response).chain(initialized).try_for_each(|sent| {
                    self.encoded.clear();
                    serde_json::to_writer(&mut self.encoded, &sent).or_refuse("DAP responses encode").map_err(io::Error::other)?;
                    write!(frames, "{LENGTH} {}{SEPARATOR}", self.encoded.len())?;
                    frames.write_all(&self.encoded)
                })
            }
            Message::Event(_) | Message::Response(_) => Ok(()),
        }
    }
}

struct Debugging {
    wire: Mutex<Framed<Join<ChildStdout, ChildStdin>, LinesCodec>>,
    held: u64,
    edits: Vec<(String, u64, bool)>,
    observed: Mutex<mpsc::UnboundedReceiver<Vec<SourceBreakpoint>>>,
    _agent: Child,
    _adapter: AbortOnDropHandle<io::Result<()>>,
    _folder: TempDir,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn bound(text: &str, delivered: &[SourceBreakpoint], held: u64, line: u64, added: bool) -> Result<(), Refused> {
    let expected = (1..=held).chain(added.then_some(line));
    let lines = delivered.iter().map(|point| point.line);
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

// --- [COMPOSITION] ---------------------------------------------------------------------

pub(super) fn cases() -> impl Iterator<Item = Case> {
    Case::awaited(
        runtime,
        [10, 1_000],
        |held| (Id::new("breakpoint-edit", "default", Size::new(held, "breakpoints")), Throughput::Elements(EDITS)),
        async |held| {
            let folder = TempDir::new_in(env!("CARGO_TARGET_TMPDIR")).or_refuse("fixture directory created")?;
            let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await.or_refuse("adapter socket bound")?;
            let address = listener.local_addr().or_refuse("adapter socket reports its address")?;
            let (notices, mut observed) = mpsc::unbounded_channel();
            let mut agent = fixture(env!("CARGO_BIN_FILE_DERANG"), &folder).arg("--folder").arg(folder.path()).stdin(Stdio::piped()).stdout(Stdio::piped()).spawn().or_refuse("derang starts")?;
            let streams = tokio::io::join(agent.stdout.take().or_refuse("derang stdout piped")?, agent.stdin.take().or_refuse("derang stdin piped")?);
            let mut wire = Framed::new(streams, LinesCodec::new());
            let attaching = tool_call(1, "session", rmcp::object!({"action": "attach", "language": "python", "address": address}));
            let mut asking = Box::pin(ask(&mut wire, &attaching));
            let (socket, _) = tokio::select! {
                biased;
                accepted = listener.accept() => accepted.or_refuse("adapter accepts the fixture client"),
                _ = &mut asking => Err(Refused::from("adapter accepts the fixture client before attach answers")),
            }?;
            let (read, write) = socket.into_split();
            let serving = FramedRead::new(read, Dap::default()).forward(FramedWrite::new(write, Replies { notices, .. }));
            let adapter = AbortOnDropHandle::new(tokio::spawn(serving));
            let attached = answer::<CallToolResult>(&asking.await.or_refuse("attach answers")?, 1)?;
            let session = spoken(&attached)?.lines().find_map(|row| row.strip_prefix("session: ")).and_then(|row| row.split([',', ' ']).next()).or_refuse("attach answers a session id")?;
            let location = |line| json!({"file": SOURCE, "line": line});
            let edit = |id, operation: &str, points| {
                let arguments = JsonObject::from_iter([("session".to_owned(), Value::from(session)), (operation.to_owned(), Value::Array(points))]);
                tool_call(id, "breakpoints", arguments)
            };
            let seeding = edit(2, "add", (1..=held).map(location).collect());
            let seeded = answer::<CallToolResult>(&ask(&mut wire, &seeding).await.or_refuse("initial breakpoints answered")?, 2)?;
            bound(spoken(&seeded)?, &observed.try_recv().or_refuse("adapter receives initial breakpoints")?, held, held + 1, false)?;
            let changes = (held + 1..=held + EDITS / 2).flat_map(|line| [("add", line, true), ("remove", line, false)]);
            let edits = changes.zip(FIRST_EDIT..).map(|((operation, line, added), id)| (edit(id, operation, vec![location(line)]), line, added));
            Ok(Debugging { wire: Mutex::new(wire), held, edits: edits.collect(), observed: Mutex::new(observed), _agent: agent, _adapter: adapter, _folder: folder })
        },
        async |debugging: &Debugging| {
            let answers = converse(&debugging.wire, debugging.edits.iter().map(|(request, ..)| request)).await.or_refuse("breakpoint edits answered")?;
            let mut observed = debugging.observed.lock().await;
            let paired = answers.into_iter().map(|answered| Ok((answered, observed.try_recv().or_refuse("one adapter request per edit")?))).collect::<Result<Vec<_>, Refused>>()?;
            Refused::unless(observed.is_empty(), "adapter sends no additional breakpoint edits")?;
            Ok(paired)
        },
        |debugging, outcome: &Result<Vec<(String, Vec<SourceBreakpoint>)>, Refused>| {
            let answers = outcome.as_ref().or_refuse("breakpoint edits answered")?;
            Refused::equal(answers.len(), debugging.edits.len(), "one answer per edit")?;
            let confirmed = iter::zip(&debugging.edits, answers).zip(FIRST_EDIT..).map(|((&(_, line, added), (answered, delivered)), id)| {
                let result = answer::<CallToolResult>(answered, id)?;
                Refused::unless(result.is_error != Some(true), "edit answered without error")?;
                bound(spoken(&result)?, delivered, debugging.held, line, added).map(|()| [line, u64::from(added)].map(u64::to_le_bytes))
            });
            confirmed.process_results(|edits| digest(edits.flatten()))
        },
    )
}
