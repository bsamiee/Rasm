use core::error::Error;
use core::iter;
use core::net::Ipv4Addr;
use core::time::Duration;
use std::io;
use std::process::Stdio;

use dap_types::messages::{Events, Message, Request, Response};
use dap_types::requests::{self, Attach, Initialize, SetBreakpoints, Threads};
use dap_types::{Breakpoint, Capabilities, SetBreakpointsArguments, SetBreakpointsResponse, SourceBreakpoint, Thread, ThreadsResponse};
use futures::future::OptionFuture;
use futures::{TryStreamExt as _, stream};
use itertools::Itertools as _;
use rasm_bench::{Case, Id, Refuse as _, Refused, Size, Throughput, decoded, digest, must};
use rmcp::model::{CallToolResult, object};
use serde_json::{Value, json};
use tempfile::TempDir;
use tokio::io::{AsyncBufReadExt as _, AsyncReadExt as _, AsyncWriteExt as _, BufReader, Join};
use tokio::net::TcpListener;
use tokio::net::tcp::{OwnedReadHalf, OwnedWriteHalf};
use tokio::process::{Child, ChildStdin, ChildStdout, Command};
use tokio::runtime::Runtime;
use tokio::sync::{Mutex, mpsc};
use tokio::task::JoinSet;
use tokio_util::codec::{Framed, LinesCodec};

use super::{answer, ask, converse, runtime, spoken, tool_call};

// --- [CONSTANTS] -----------------------------------------------------------------------

const HELD: [usize; 2] = [10, 1000];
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
    _adapter: JoinSet<Result<(), Box<dyn Error + Send + Sync>>>,
    _folder: TempDir,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

async fn frame(reader: &mut BufReader<OwnedReadHalf>) -> Result<Option<Message>, Box<dyn Error + Send + Sync>> {
    OptionFuture::from((&mut *reader).lines().next_line().await?.map(async move |header| {
        let length = header.trim().strip_prefix("Content-Length:").and_then(|length| length.trim().parse().ok()).ok_or_else(|| io::Error::from(io::ErrorKind::InvalidData))?;
        ((&mut *reader).lines().next_line().await?.as_deref() == Some("")).then_some(()).ok_or_else(|| io::Error::from(io::ErrorKind::InvalidData))?;
        let mut body = vec![0; length];
        reader.read_exact(&mut body).await?;
        Ok(decoded(&body, "DAP message decodes")?)
    }))
    .await
    .transpose()
}

fn reply(Request { seq, command, arguments }: Request, observed: &mpsc::UnboundedSender<Vec<SourceBreakpoint>>) -> Result<impl Iterator<Item = Message>, Box<dyn Error + Send + Sync>> {
    let body = match command.as_str() {
        <Initialize as requests::Request>::COMMAND => Some(serde_json::to_value(Capabilities { supports_configuration_done_request: Some(true), ..Capabilities::default() })?),
        <SetBreakpoints as requests::Request>::COMMAND => {
            let placed = serde_path_to_error::deserialize::<_, SetBreakpointsArguments>(arguments.unwrap_or(Value::Null))?.breakpoints.unwrap_or_default();
            let breakpoints = placed.iter().map(|source| Breakpoint {
                id: Some(source.line),
                verified: true,
                message: None,
                source: None,
                line: Some(source.line),
                column: None,
                end_line: None,
                end_column: None,
                instruction_reference: None,
                offset: None,
                reason: None,
            });
            let response = serde_json::to_value(SetBreakpointsResponse { breakpoints: breakpoints.collect() })?;
            observed.send(placed)?;
            Some(response)
        }
        <Threads as requests::Request>::COMMAND => Some(serde_json::to_value(ThreadsResponse { threads: vec![Thread { id: 1, name: "main".to_owned() }] })?),
        _ => None,
    };
    let initialized = (command == <Attach as requests::Request>::COMMAND).then(|| Message::Event(Box::new(Events::Initialized(None))));
    Ok(iter::once(Message::Response(Response { seq, request_seq: seq, success: true, command, body, message: None })).chain(initialized))
}

async fn adapter(listener: TcpListener, observed: mpsc::UnboundedSender<Vec<SourceBreakpoint>>) -> Result<(), Box<dyn Error + Send + Sync>> {
    let (socket, _) = listener.accept().await?;
    let (read, output) = socket.into_split();
    let requests = stream::try_unfold(BufReader::new(read), async |mut reader| Ok::<_, Box<dyn Error + Send + Sync>>(frame(&mut reader).await?.map(|message| (message, reader))));
    requests
        .try_fold(output, async |mut writer: OwnedWriteHalf, message| {
            let framed = match message {
                Message::Request(request) =>
                    reply(request, &observed)?.map(|sent| serde_json::to_string(&sent).map(|encoded| format!("Content-Length: {}\r\n\r\n{encoded}", encoded.len()))).collect::<Result<String, _>>()?,
                Message::Event(_) | Message::Response(_) => String::new(),
            };
            writer.write_all(framed.as_bytes()).await?;
            Ok::<_, Box<dyn Error + Send + Sync>>(writer)
        })
        .await
        .map(drop)
}

fn bound(text: &str, delivered: &[SourceBreakpoint], held: usize, line: usize, added: bool) -> Result<(), Refused> {
    let expected = (1..=held).chain(added.then_some(line)).map(usize::strict_cast::<u64>);
    Refused::unless(delivered.iter().map(|point| point.line).sorted_unstable().eq(expected), "adapter receives the held breakpoints and the active edit")?;
    let omitted = text.lines().next_back().and_then(|row| row.strip_prefix("more: ")).and_then(|tail| tail.split_whitespace().next());
    let hidden = omitted.map(str::parse::<usize>).transpose().or_refuse("answer budget reports the hidden row count")?.unwrap_or_default();
    let visible = text.lines().filter(|row| row.starts_with("breakpoint ") && row.ends_with(": bound")).count();
    Refused::equal(visible + hidden, delivered.len(), "answer accounts for all bound breakpoints")?;
    let shown = text.contains(&format!("{SOURCE}:{line}:"));
    Refused::unless(shown == added || (added && hidden > 0), "answer displays the edit while in budget")
}

async fn debugging(held: usize) -> Result<Debugging, Box<dyn Error>> {
    let folder = TempDir::new_in(env!("CARGO_TARGET_TMPDIR"))?;
    let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await?;
    let address = listener.local_addr()?;
    let (notices, mut observed) = mpsc::unbounded_channel();
    let mut serving = JoinSet::new();
    drop(serving.spawn(adapter(listener, notices)));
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
        .spawn()?;
    let streams = tokio::io::join(agent.stdout.take().or_refuse("derang stdout piped")?, agent.stdin.take().or_refuse("derang stdin piped")?);
    let mut wire = Framed::new(streams, LinesCodec::new());
    let attached = answer::<CallToolResult>(ask(&mut wire, &tool_call(1, "session", object(json!({"action": "attach", "language": "python", "address": address})))).await?.as_bytes(), 1)?;
    let session = spoken(&attached)?.lines().find_map(|row| row.strip_prefix("session: ")).and_then(|row| row.split([',', ' ']).next()).or_refuse("attach answers a session id")?.to_owned();
    let placed = (1..=held).map(|line| json!({"file": SOURCE, "line": line})).collect::<Vec<_>>();
    let seeded = answer::<CallToolResult>(ask(&mut wire, &tool_call(2, "breakpoints", object(json!({"session": session, "add": placed})))).await?.as_bytes(), 2)?;
    bound(spoken(&seeded)?, &observed.try_recv()?, held, held + 1, false)?;
    let edits = (0..EDITS).zip(FIRST_EDIT..).map(|(index, id)| {
        let (line, added) = (held + 1 + index / 2, index.is_multiple_of(2));
        let change = if added { json!({"session": session, "add": [{"file": SOURCE, "line": line}]}) } else { json!({"session": session, "remove": [format!("{SOURCE}:{line}")]}) };
        (tool_call(id, "breakpoints", object(change)), line, added)
    });
    Ok(Debugging { wire: Mutex::new(wire), held, edits: edits.collect(), observed: Mutex::new(observed), _agent: agent, _adapter: serving, _folder: folder })
}

async fn toggle(debugging: &Debugging) -> Result<Vec<(String, Vec<SourceBreakpoint>)>, Refused> {
    let answers = converse(&debugging.wire, debugging.edits.iter().map(|(request, _, _)| request)).await.or_refuse("breakpoint edits answered")?;
    let mut observed = debugging.observed.lock().await;
    let paired = answers.into_iter().map(|answer| observed.try_recv().or_refuse("one adapter request per edit").map(|request| (answer, request))).collect::<Result<_, _>>()?;
    Refused::unless(observed.is_empty(), "adapter sends no additional breakpoint edits")?;
    Ok(paired)
}

fn toggled(debugging: &Debugging, answers: &Result<Vec<(String, Vec<SourceBreakpoint>)>, Refused>) -> Result<u64, Refused> {
    let answers = answers.as_ref().or_refuse("breakpoint edits answered")?;
    Refused::equal(answers.len(), debugging.edits.len(), "one answer per edit")?;
    iter::zip(&debugging.edits, answers).zip(FIRST_EDIT..).try_for_each(|((&(_, line, added), (answered, delivered)), id)| {
        let result = answer::<CallToolResult>(answered.as_bytes(), id)?;
        Refused::unless(result.is_error != Some(true), "edit answered without error")?;
        bound(spoken(&result)?, delivered, debugging.held, line, added)
    })?;
    Ok(digest(debugging.edits.iter().map(|&(_, line, added)| [line.strict_cast::<u64>(), u64::from(added)].map(u64::to_le_bytes).concat())))
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub(crate) fn cases() -> impl Iterator<Item = Case> {
    HELD.into_iter().map(|held| {
        Case::awaited(
            runtime,
            Id::new("breakpoint-edit", "default", Size::new(held.strict_cast(), "breakpoints")),
            Throughput::Elements(EDITS.strict_cast()),
            move |runtime: &Runtime| must(runtime.block_on(debugging(held))),
            toggle,
            toggled,
        )
        .pooled()
        .measured_for(Duration::from_secs(20))
    })
}
