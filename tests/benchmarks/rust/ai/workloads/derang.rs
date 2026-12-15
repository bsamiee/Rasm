use core::iter;
use core::net::Ipv4Addr;
use core::time::Duration;
use std::process::Stdio;

use criterion::Throughput;
use dap_types::messages::{Events, Message, Request, Response};
use dap_types::requests::{Attach, Initialize, Request as _, SetBreakpoints, Threads};
use dap_types::{Breakpoint, Capabilities, SetBreakpointsArguments, SetBreakpointsResponse, SourceBreakpoint, Thread, ThreadsResponse};
use futures::future::OptionFuture;
use futures::{TryStreamExt as _, stream};
use itertools::Itertools as _;
use rasm_bench::{Case, Id, Refuse as _, Refused, Size, decoded, digest, must};
use rmcp::model::{CallToolResult, object};
use serde_json::{Value, json};
use strum::VariantArray;
use tempfile::TempDir;
use tokio::io::{AsyncBufReadExt as _, AsyncReadExt as _, AsyncWriteExt as _, BufReader, Join};
use tokio::net::TcpListener;
use tokio::process::{Child, ChildStdin, ChildStdout, Command};
use tokio::runtime::Runtime;
use tokio::sync::{Mutex, mpsc};
use tokio::task::JoinSet;
use tokio_util::codec::{Framed, LinesCodec};

use super::{answer, ask, converse, runtime, spoken, tool_call};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy, VariantArray)]
enum Reply {
    Initialize,
    Breakpoints,
    Threads,
    Attach,
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const EDITS: usize = 8;
const SOURCE: &str = "<bench-asset>";
const FIRST_EDIT: i64 = 3;

// --- [SERVICES] ------------------------------------------------------------------------

struct Debugging {
    wire: Mutex<Framed<Join<ChildStdout, ChildStdin>, LinesCodec>>,
    held: usize,
    edits: Vec<(String, usize, bool)>,
    observed: Mutex<mpsc::UnboundedReceiver<Vec<SourceBreakpoint>>>,
    _agent: Child,
    _adapter: JoinSet<Result<(), Refused>>,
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
    [10_usize, 1_000].into_iter().map(|held| {
        Case::awaited(
            runtime,
            Id::new("breakpoint-edit", "default", Size::new(held.strict_cast(), "breakpoints")),
            Throughput::Elements(EDITS.strict_cast()),
            move |runtime: &Runtime| {
                must(runtime.block_on(async move {
                    let folder = TempDir::new_in(env!("CARGO_TARGET_TMPDIR")).or_refuse("fixture directory created")?;
                    let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await.or_refuse("adapter socket bound")?;
                    let address = listener.local_addr().or_refuse("adapter socket reports its address")?;
                    let (notices, mut observed) = mpsc::unbounded_channel();
                    let mut serving = JoinSet::new();
                    drop(serving.spawn(async move {
                        const LENGTH: &str = "Content-Length:";
                        let (socket, _) = listener.accept().await.or_refuse("adapter accepts the fixture client")?;
                        let (read, output) = socket.into_split();
                        stream::try_unfold(BufReader::new(read), async |mut reader| {
                            let first = (&mut reader).lines().next_line().await.or_refuse("DAP length header read")?;
                            OptionFuture::from(first.map(async |header| {
                                let length = header.trim().strip_prefix(LENGTH).or_refuse("DAP frame states its length")?.trim().parse().or_refuse("DAP length parses")?;
                                Refused::unless((&mut reader).lines().next_line().await.or_refuse("DAP separator read")?.as_deref() == Some(""), "DAP header ends with a blank line")?;
                                let mut body = vec![0; length];
                                reader.read_exact(&mut body).await.or_refuse("DAP body read")?;
                                decoded(&body, "DAP message decodes")
                            }))
                            .await
                            .transpose()
                            .map(|message| message.map(|message| (message, reader)))
                        })
                        .try_fold(output, async |mut writer, message| {
                            let framed = match message {
                                Message::Request(Request { seq, command, arguments }) => {
                                    let kind = Reply::VARIANTS.iter().copied().find(|kind| {
                                        command
                                            == match kind {
                                                Reply::Initialize => Initialize::COMMAND,
                                                Reply::Breakpoints => SetBreakpoints::COMMAND,
                                                Reply::Threads => Threads::COMMAND,
                                                Reply::Attach => Attach::COMMAND,
                                            }
                                    });
                                    let body = match kind {
                                        Some(Reply::Initialize) => serde_json::to_value(Capabilities { supports_configuration_done_request: Some(true), ..Capabilities::default() }).map(Some),
                                        Some(Reply::Breakpoints) => {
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
                                        Some(Reply::Threads) => serde_json::to_value(ThreadsResponse { threads: vec![Thread { id: 1, name: "main".to_owned() }] }).map(Some),
                                        Some(Reply::Attach) | None => Ok(None),
                                    }
                                    .or_refuse("DAP reply body encodes")?;
                                    let initialized = matches!(kind, Some(Reply::Attach)).then(|| Message::Event(Box::new(Events::Initialized(None))));
                                    iter::once(Message::Response(Response { seq, request_seq: seq, success: true, command, body, message: None }))
                                        .chain(initialized)
                                        .map(|sent| serde_json::to_string(&sent).map(|encoded| format!("{LENGTH} {}\r\n\r\n{encoded}", encoded.len())))
                                        .collect::<Result<String, _>>()
                                        .or_refuse("DAP responses encode")?
                                }
                                Message::Event(_) | Message::Response(_) => String::new(),
                            };
                            writer.write_all(framed.as_bytes()).await.or_refuse("DAP responses written")?;
                            Ok(writer)
                        })
                        .await
                        .map(drop)
                    }));
                    let mut agent = Command::new(env!("CARGO_BIN_FILE_DERANG"))
                        .arg("--folder")
                        .arg(folder.path())
                        .arg("--output-dir")
                        .arg(folder.path())
                        .env("HOME", folder.path())
                        .env("TMPDIR", folder.path())
                        .current_dir(folder.path())
                        .stdin(Stdio::piped())
                        .stdout(Stdio::piped())
                        .stderr(Stdio::null())
                        .kill_on_drop(true)
                        .spawn()
                        .or_refuse("derang starts")?;
                    let streams = tokio::io::join(agent.stdout.take().or_refuse("derang stdout piped")?, agent.stdin.take().or_refuse("derang stdin piped")?);
                    let mut wire = Framed::new(streams, LinesCodec::new());
                    let attaching = tool_call(1, "session", object(json!({"action": "attach", "language": "python", "address": address})));
                    let attached = answer::<CallToolResult>(ask(&mut wire, &attaching).await.or_refuse("attach answers")?.as_bytes(), 1)?;
                    let session =
                        spoken(&attached)?.lines().find_map(|row| row.strip_prefix("session: ")).and_then(|row| row.split([',', ' ']).next()).or_refuse("attach answers a session id")?.to_owned();
                    let placed = (1..=held).map(|line| json!({"file": SOURCE, "line": line})).collect::<Vec<_>>();
                    let seeding = tool_call(2, "breakpoints", object(json!({"session": session, "add": placed})));
                    let seeded = answer::<CallToolResult>(ask(&mut wire, &seeding).await.or_refuse("initial breakpoints answered")?.as_bytes(), 2)?;
                    bound(spoken(&seeded)?, &observed.try_recv().or_refuse("adapter receives initial breakpoints")?, held, held + 1, false)?;
                    let edits = (0..EDITS).zip(FIRST_EDIT..).map(|(index, id)| {
                        let (line, added) = (held + 1 + index / 2, index.is_multiple_of(2));
                        let change = if added { json!({"session": session, "add": [{"file": SOURCE, "line": line}]}) } else { json!({"session": session, "remove": [format!("{SOURCE}:{line}")]}) };
                        (tool_call(id, "breakpoints", object(change)), line, added)
                    });
                    Ok::<_, Refused>(Debugging { wire: Mutex::new(wire), held, edits: edits.collect(), observed: Mutex::new(observed), _agent: agent, _adapter: serving, _folder: folder })
                }))
            },
            async |debugging: &Debugging| {
                let answers = converse(&debugging.wire, debugging.edits.iter().map(|(request, ..)| request)).await.or_refuse("breakpoint edits answered")?;
                let mut observed = debugging.observed.lock().await;
                let paired = answers.into_iter().map(|answered| observed.try_recv().or_refuse("one adapter request per edit").map(|request| (answered, request))).collect::<Result<Vec<_>, _>>()?;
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
        .pooled()
        .measured_for(Duration::from_secs(20))
    })
}
