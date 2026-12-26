use core::time::Duration;
use core::{future, iter};
use std::env;
use std::io::{self, Write};
use std::process::{self, Stdio};
use std::time::{Instant, SystemTime};

use futures::future::join_all;
use futures::{FutureExt as _, TryStreamExt as _};
use itertools::Itertools as _;
use rasm_processes::Group;
use serde::Serialize;
use serde_json::{Map, Value};
use tokio::io::{AsyncBufReadExt as _, AsyncRead, BufReader};
use tokio::process::Command;
use tokio::runtime::Handle;
use tokio_stream::wrappers::SplitStream;

use super::route::READ_ENV;
use crate::config::Shards;
use crate::errors::{AppError, EXIT_TOOL_FAILURE};
use crate::output::{self, Seconds};
use crate::project::{Definition, Workspace};
use crate::runs::{self, Call, HistoryEntry, SHARD_ENV};
use crate::signals::Interrupts;
use crate::stream::Stream;
use crate::transport::TransferError;
use crate::{Context, system, telemetry};

// --- [TYPES] ---------------------------------------------------------------------------

pub(super) struct Split {
    pub(super) length: usize,
    lists: Vec<Vec<String>>,
    call: Call,
}

#[derive(Serialize)]
struct Ended<'split> {
    at: String,
    #[serde(flatten)]
    call: &'split Call,
    shards: usize,
    command_seconds: Option<Seconds>,
    exit_code: u8,
    seconds: Seconds,
}

#[derive(Serialize)]
struct Finished {
    kind: &'static str,
    exit_code: u8,
    shards: Vec<Shard>,
}

#[derive(Serialize)]
struct Shard {
    shard: String,
    exit_code: Option<u8>,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn of(ctx: &Context, workspace: &Workspace, project: &Definition, words: &[String]) -> Option<Split> {
    env::var_os(SHARD_ENV).is_none().then_some(())?;
    let stated = project.config.run.shards.iter().filter_map(|(prefix, row)| {
        let length = prefix.split_whitespace().count();
        (length > 0 && words.iter().take(length).map(String::as_str).eq(prefix.split_whitespace())).then_some((length, row))
    });
    let (length, row) = stated.max_by_key(|(length, _)| *length)?;
    let command = project.routed_command(words);
    let lists = match row {
        Shards::Stated(lists) => lists.iter().filter(|list| !list.is_empty()).cloned().collect_vec(),
        Shards::Counted(list) => {
            let options = list.iter().filter(|held| held.starts_with('-')).map(|held| option(held));
            let is_part = words.iter().map(|word| option(word)).any(|word| options.clone().any(|held| held == word));
            let records = (!is_part).then(|| runs::past(&ctx.paths, &project.name, |record| record.project.as_deref() == Some(&project.name)).ok()).flatten()?;
            let count = counted(&records, &command, project.settings.spares.saturating_add(1))?;
            let total = count.to_string();
            let part = |index: u32| {
                let index = index.to_string();
                list.iter().map(|word| word.replace("<index>", &index).replace("<count>", &total)).collect()
            };
            (1..=count).map(part).collect()
        }
    };
    (!lists.is_empty()).then(|| Split { length, lists, call: Call { kind: "shards", command, project: Some(project.name.clone()), workspace: Some(workspace.key()) } })
}

fn option(word: &str) -> &str { word.split_once('=').map_or(word, |(name, _)| name) }

fn counted(past: &[HistoryEntry], command: &str, limit: u32) -> Option<u32> {
    let (at, last) = runs::closest(past, command, HistoryEntry::is_whole)?;
    let work = last.command_duration()?;
    let split = runs::closest(past, command, HistoryEntry::is_split);
    let recent = split.map(|(_, ended)| ended);
    let mut starts = past.iter().filter_map(HistoryEntry::start_duration).collect_vec();
    let start = match starts.as_mut_slice() {
        [] => None,
        starts => Some(*starts.select_nth_unstable_by(starts.len() / 2, f64::total_cmp).1),
    }?;
    let repeated = recent.and_then(|ended| ended.command_seconds.zip(ended.shards)).map_or(0.0, |(summed, shards)| (summed - work).max(0.0) / (shards as f64 - 1.0));
    let whole = split.filter(|(then, _)| *then < at).and_then(|(_, ended)| ended.command_seconds).map_or(work, |summed| summed.min(work));
    let count = parts(whole - repeated, start, limit);
    (count > 1 && recent.and_then(|ended| ended.seconds).is_none_or(|wall| wall < work)).then_some(count)
}

fn parts(shared: f64, start: f64, limit: u32) -> u32 {
    let affordable = |count| f64::from(count) * f64::from(count - 1) * start <= shared;
    let limit = limit.max(1);
    match limit {
        paid if affordable(paid) => paid,
        _ => iter::successors(Some((1_u32, limit)), |&(low, high)| {
            (low < high).then(|| {
                let mid = low.midpoint(high) + 1;
                match affordable(mid) {
                    true => (mid, high),
                    false => (low, mid - 1),
                }
            })
        })
        .last()
        .map_or(1, |(count, _)| count),
    }
}

pub(super) fn run(ctx: &Context, at: usize, split: &Split) -> Result<u8, AppError> {
    let (started, began, since, lists) = (SystemTime::now(), Instant::now(), runs::rfc3339(system::now_ms()), &split.lists);
    let argv = env::args_os().collect_vec();
    let (program, head, tail) = (&argv[0], &argv[1..at], &argv[at..]);
    let interrupts = Interrupts::install()?;
    let attempt = async |shard: &str, list: &[String]| {
        let mut command = Command::new(program);
        command.args(head).args(list).args(tail).env(SHARD_ENV, shard).env(READ_ENV, "1").stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::piped());
        let ended = async {
            let mut group = Group::spawn(command, Duration::ZERO)?;
            let (stdout, stderr) = (group.stdout().take(), group.stderr().take());
            let relayed = async { tokio::join!(relay(stdout, io::stdout(), shard, ctx.out.json), relay(stderr, io::stderr(), shard, false)) };
            group.reap(Duration::from_mins(10), interrupts.raised().map(|_| Duration::ZERO), relayed).await
        };
        let ended = ended.await.inspect_err(|error| output::note(format_args!("shard {shard}: {error}")));
        ended.ok().and_then(|(status, _)| u8::try_from(status.code()?).ok()).filter(|code| *code != EXIT_TOOL_FAILURE)
    };
    let numbered = async |(index, list): (usize, &Vec<String>)| {
        let shard = format!("{}/{}", index + 1, lists.len());
        let exit_code = match attempt(&shard, list).await {
            None if interrupts.exit_status().is_none() => {
                output::note(format_args!("shard {shard} ended 125; running it again"));
                attempt(&shard, list).await
            }
            ended => ended,
        };
        Shard { shard, exit_code }
    };
    let shards = Handle::current().block_on(join_all(lists.iter().enumerate().map(numbered)));
    let highest = shards.iter().map(|shard| shard.exit_code).try_fold(0, |highest, exit_code| exit_code.map(|exit_code| exit_code.max(highest)));
    let exit_code = interrupts.exit_status().or(highest).unwrap_or(EXIT_TOOL_FAILURE);
    let parent = process::id();
    let written = runs::past(&ctx.paths, &format!("\"split\":{parent}"), |part| part.split == Some(parent) && part.exit_code.is_some() && part.at.as_deref() >= Some(since.as_str()));
    let elapsed = Seconds::since(began);
    let command_seconds = written.as_ref().ok().and_then(|parts| {
        let ran = parts.iter().filter_map(HistoryEntry::command_duration).collect_vec();
        (ran.len() == shards.len()).then(|| ran.iter().sum::<f64>().into())
    });
    let recorded = written
        .map_err(TransferError::io("reading the shards' run records"))
        .and_then(|_| runs::append(&ctx.paths, &Ended { at: since, call: &split.call, shards: shards.len(), command_seconds, exit_code, seconds: elapsed }));
    recorded.unwrap_or_else(|error| output::note(format_args!("warning: could not record the split: {error}")));
    telemetry::emit_shards(split.call.project.as_deref(), shards.len(), command_seconds.map(Seconds::value), exit_code, elapsed.value(), started);
    let failed = shards.iter().filter(|ended| ended.exit_code != Some(0)).collect_vec();
    let listed = failed.iter().format_with(", ", |ended, print| match ended.exit_code {
        Some(code) => print(&format_args!("[{}] exit {code}", ended.shard)),
        None => print(&format_args!("[{}] no result", ended.shard)),
    });
    match (ctx.out.json, failed.len()) {
        (true, _) => Stream::new(true).result(Finished { kind: "run", exit_code, shards }),
        (false, 0) => output::note(format_args!("{0} of {0} shards passed", shards.len())),
        (false, count) => output::note(format_args!("{count} of {} shards failed: {listed}", shards.len())),
    }
    Ok(exit_code)
}

async fn relay(from: Option<impl AsyncRead + Unpin>, mut to: impl Write, shard: &str, json: bool) -> io::Result<()> {
    let lines = SplitStream::new(BufReader::new(from.ok_or(io::ErrorKind::BrokenPipe)?).split(b'\n'));
    let mut output = format!("[{shard}] ").into_bytes();
    let prefix = output.len();
    lines
        .try_for_each(|line| {
            let frame = json.then(|| serde_json::from_slice::<Map<String, Value>>(&line).ok()).flatten().map(|mut frame| {
                frame.get_mut("type").filter(|kind| **kind == "result").into_iter().for_each(|kind| *kind = "shard".into());
                frame.insert("shard".to_owned(), shard.into());
                format!("{}\n", Value::Object(frame))
            });
            future::ready(
                match frame {
                    Some(frame) => to.write_all(frame.as_bytes()),
                    None => {
                        output.truncate(prefix);
                        output.extend_from_slice(&line);
                        output.push(b'\n');
                        to.write_all(&output)
                    }
                }
                .and_then(|()| to.flush()),
            )
        })
        .await
}
