use core::future::ready;
use core::iter;
use core::net::Ipv4Addr;
use core::pin::pin;
use core::time::Duration;
use std::io;
use std::process::Stdio;

use bytes::{Bytes, BytesMut};
use criterion::Throughput;
use dap_types::messages::{Events, Message, Request, Response};
use dap_types::requests::{Attach, Initialize, Request as _, SetBreakpoints, Threads};
use dap_types::{Breakpoint, Capabilities, SetBreakpointsArguments, SetBreakpointsResponse, SourceBreakpoint, Thread, ThreadsResponse};
use futures::future::{self, Either};
use futures::{StreamExt as _, TryStreamExt as _};
use itertools::Itertools as _;
use rasm_bench::{Case, Id, Refuse as _, Refused, Size, decoded, digest};
use rmcp::model::{CallToolResult, object};
use serde_json::{Value, json};
use strum::VariantArray;
use tempfile::TempDir;
use tokio::io::Join;
use tokio::net::TcpListener;
use tokio::process::{Child, ChildStdin, ChildStdout, Command};
use tokio::sync::{Mutex, mpsc};
use tokio::task::JoinSet;
use tokio_util::codec::{BytesCodec, Decoder, Framed, FramedRead, FramedWrite, LinesCodec};

use super::{answer, ask, converse, runtime, spoken, tool_call};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy, VariantArray)]
enum Reply {
    Initialize,
    Breakpoints,
    Threads,
    Attach,
}

impl Reply {
    fn framed(message: Message, notices: &mpsc::UnboundedSender<Vec<SourceBreakpoint>>) -> Result<Bytes, Refused> {
        match message {
            Message::Request(Request { seq, command, arguments }) => {
                let kind = Self::VARIANTS.iter().copied().find(|kind| {
                    command
                        == match kind {
                            Self::Initialize => Initialize::COMMAND,
                            Self::Breakpoints => SetBreakpoints::COMMAND,
                            Self::Threads => Threads::COMMAND,
                            Self::Attach => Attach::COMMAND,
                        }
                });
                let body = match kind {
                    Some(Self::Initialize) => serde_json::to_value(Capabilities { supports_configuration_done_request: Some(true), ..Capabilities::default() }).map(Some),
                    Some(Self::Breakpoints) => {
                        let placed = serde_path_to_error::deserialize::<_, SetBreakpointsArguments>(arguments.unwrap_or(Value::Null))
                            .or_refuse("DAP breakpoint arguments decode")?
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
                        let response = serde_json::to_value(SetBreakpointsResponse { breakpoints: breakpoints.collect() }).or_refuse("DAP breakpoint reply encodes")?;
                        notices.send(placed).or_refuse("benchmark receives breakpoint changes")?;
                        Ok(Some(response))
                    }
                    Some(Self::Threads) => serde_json::to_value(ThreadsResponse { threads: vec![Thread { id: 1, name: "main".to_owned() }] }).map(Some),
                    Some(Self::Attach) | None => Ok(None),
                }
                .or_refuse("DAP reply body encodes")?;
                let initialized = matches!(kind, Some(Self::Attach)).then(|| Message::Event(Box::new(Events::Initialized(None))));
                iter::once(Message::Response(Response { seq, request_seq: seq, success: true, command, body, message: None }))
                    .chain(initialized)
                    .map(|sent| serde_json::to_string(&sent).map(|encoded| format!("{LENGTH} {}\r\n\r\n{encoded}", encoded.len())))
                    .collect::<Result<String, _>>()
                    .map(Bytes::from)
                    .or_refuse("DAP responses encode")
            }
            Message::Event(_) | Message::Response(_) => Ok(Bytes::new()),
        }
    }
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const EDITS: usize = 8;
const SOURCE: &str = "<bench-asset>";
const FIRST_EDIT: i64 = 3;
const LENGTH: &str = "Content-Length:";

// --- [SERVICES] ------------------------------------------------------------------------

struct Dap;

impl Decoder for Dap {
    type Item = Message;
    type Error = io::Error;

    fn decode(&mut self, src: &mut BytesMut) -> io::Result<Option<Message>> {
        match src.windows(4).position(|window| window == b"\r\n\r\n") {
            None => Ok(None),
            Some(header) => {
                let stated = str::from_utf8(&src[..header]).map_err(io::Error::other)?.trim().strip_prefix(LENGTH).or_refuse("DAP frame states its length").map_err(io::Error::other)?;
                let end = header + 4 + stated.trim().parse::<usize>().map_err(io::Error::other)?;
                (src.len() >= end).then(|| decoded(&src.split_to(end)[header + 4..], "DAP message decodes")).transpose().map_err(io::Error::other)
            }
        }
    }
}

struct Debugging {
    wire: Mutex<Framed<Join<ChildStdout, ChildStdin>, LinesCodec>>,
    held: usize,
    edits: Vec<(String, usize, bool)>,
    observed: Mutex<mpsc::UnboundedReceiver<Vec<SourceBreakpoint>>>,
    _agent: Child,
    _adapter: JoinSet<io::Result<()>>,
    _folder: TempDir,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn bound(text: &str, delivered: &[SourceBreakpoint], held: usize, line: usize, added: bool) -> Result<(), Refused> {
    let expected = (1..=held).chain(added.then_some(line)).map(usize::strict_cast::<u64>);
    Refused::unless(delivered.iter().map(|point| point.line).sorted_unstable().eq(expected), "adapter receives the held breakpoints and the active edit")?;
    let omitted = text.lines().next_back().and_then(|row| row.strip_prefix("more: ")).and_then(|tail| tail.split_whitespace().next());
    let hidden = omitted.map(str::parse::<usize>).transpose().or_refuse("answer budget reports the hidden row count")?.unwrap_or_default();
    let visible = text.lines().filter(|row| row.starts_with("breakpoint ") && row.ends_with(": bound")).count();
    Refused::equal(visible + hidden, delivered.len(), "answer accounts for all bound breakpoints")?;
    let shown = text
        .lines()
        .filter_map(|row| row.strip_prefix("breakpoint ")?.strip_prefix(SOURCE)?.strip_prefix(':')?.split_once(':'))
        .map(|(position, _)| position.parse::<usize>().or_refuse("answer reports a breakpoint line"))
        .process_results(|mut positions| positions.any(|position| position == line))?;
    Refused::unless(shown == added || (added && hidden > 0), "answer displays the edit while in budget")
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub(crate) fn cases() -> impl Iterator<Item = Case> {
    Case::awaited(
        runtime,
        [10_usize, 1_000],
        |held| (Id::new("breakpoint-edit", "default", Size::new(held.strict_cast(), "breakpoints")), Throughput::Elements(EDITS.strict_cast())),
        async |held| {
            let folder = TempDir::new_in(env!("CARGO_TARGET_TMPDIR")).or_refuse("fixture directory created")?;
            let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await.or_refuse("adapter socket bound")?;
            let address = listener.local_addr().or_refuse("adapter socket reports its address")?;
            let (notices, mut observed) = mpsc::unbounded_channel();
            let mut agent = Command::new(env!("CARGO_BIN_FILE_DERANG"))
                .arg("--folder")
                .arg(folder.path())
                .arg("--output-dir")
                .arg(folder.path())
                .env("HOME", folder.path())
                .env("TMPDIR", folder.path())
                .current_dir(&folder)
                .stdin(Stdio::piped())
                .stdout(Stdio::piped())
                .stderr(Stdio::null())
                .kill_on_drop(true)
                .spawn()
                .or_refuse("derang starts")?;
            let streams = tokio::io::join(agent.stdout.take().or_refuse("derang stdout piped")?, agent.stdin.take().or_refuse("derang stdin piped")?);
            let mut wire = Framed::new(streams, LinesCodec::new());
            let attaching = tool_call(1, "session", object(json!({"action": "attach", "language": "python", "address": address})));
            let (accepting, asking) = (pin!(listener.accept()), Box::pin(ask(&mut wire, &attaching)));
            let (accepted, asking) = match future::select(accepting, asking).await {
                Either::Left((accepted, asking)) => Ok((accepted, asking)),
                Either::Right(_) => Err(Refused::from("adapter accepts the fixture client before attach answers")),
            }?;
            let (read, write) = accepted.or_refuse("adapter accepts the fixture client")?.0.into_split();
            let mut serving = JoinSet::new();
            drop(
                serving
                    .spawn(FramedRead::new(read, Dap).and_then(move |message| ready(Reply::framed(message, &notices).map_err(io::Error::other))).forward(FramedWrite::new(write, BytesCodec::new()))),
            );
            let attached = answer::<CallToolResult>(asking.await.or_refuse("attach answers")?.as_bytes(), 1)?;
            let session = spoken(&attached)?.lines().find_map(|row| row.strip_prefix("session: ")).and_then(|row| row.split([',', ' ']).next()).or_refuse("attach answers a session id")?.to_owned();
            let placed = (1..=held).map(|line| json!({"file": SOURCE, "line": line})).collect::<Vec<_>>();
            let seeding = tool_call(2, "breakpoints", object(json!({"session": session, "add": placed})));
            let seeded = answer::<CallToolResult>(ask(&mut wire, &seeding).await.or_refuse("initial breakpoints answered")?.as_bytes(), 2)?;
            bound(spoken(&seeded)?, &observed.try_recv().or_refuse("adapter receives initial breakpoints")?, held, held + 1, false)?;
            let changes = (0..EDITS / 2).flat_map(|step| {
                let line = held + 1 + step;
                [(json!({"session": session, "add": [{"file": SOURCE, "line": line}]}), line, true), (json!({"session": session, "remove": [format!("{SOURCE}:{line}")]}), line, false)]
            });
            let edits = changes.zip(FIRST_EDIT..).map(|((change, line, added), id)| (tool_call(id, "breakpoints", object(change)), line, added));
            Ok(Debugging { wire: Mutex::new(wire), held, edits: edits.collect(), observed: Mutex::new(observed), _agent: agent, _adapter: serving, _folder: folder })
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
            iter::zip(&debugging.edits, answers).zip(FIRST_EDIT..).try_for_each(|((&(_, line, added), (answered, delivered)), id)| {
                let result = answer::<CallToolResult>(answered.as_bytes(), id)?;
                Refused::unless(result.is_error != Some(true), "edit answered without error")?;
                bound(spoken(&result)?, delivered, debugging.held, line, added)
            })?;
            Ok(digest(debugging.edits.iter().map(|&(_, line, added)| [line.strict_cast::<u64>(), u64::from(added)].map(u64::to_le_bytes).concat())))
        },
    )
    .map(Case::pooled)
    .map(|case| case.measured_for(Duration::from_secs(20)))
}
