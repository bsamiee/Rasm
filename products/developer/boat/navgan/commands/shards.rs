use core::future;
use core::time::Duration;
use std::env;
use std::io::{self, Write};
use std::process::Stdio;

use futures::future::join_all;
use futures::{FutureExt as _, TryStreamExt as _};
use itertools::Itertools as _;
use jiff::Timestamp;
use rasm_processes::Group;
use serde::Serialize;
use tokio::io::AsyncRead;
use tokio::process::Command;
use tokio::runtime::Handle;
use tokio::time::Instant;
use tokio_util::codec::{AnyDelimiterCodec, FramedRead};

use super::route::READ_ENV;
use crate::config::Shards;
use crate::errors::{AppError, EXIT_TOOL_FAILURE};
use crate::output::{self, Output, Seconds};
use crate::project::{Definition, Workspace};
use crate::runs::{self, Call, SHARD_ENV};
use crate::signals::Interrupts;
use crate::stream::Stream;
use crate::transport::TransferError;
use crate::{Context, system, telemetry};

// --- [TYPES] ---------------------------------------------------------------------------

pub(super) struct Split {
    trailing: usize,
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
    shards: Vec<Outcome>,
}

#[derive(Serialize)]
struct Outcome {
    shard: String,
    exit_code: Option<u8>,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn of(ctx: &Context, workspace: &Workspace, project: &Definition, words: &[String], render: impl FnOnce() -> String) -> Option<Split> {
    env::var_os(SHARD_ENV).is_none().then_some(())?;
    let matched = project.config.run.shards.iter().filter_map(|(prefix, row)| {
        let length = prefix.split_whitespace().count();
        (length > 0 && words.iter().take(length).map(String::as_str).eq(prefix.split_whitespace())).then_some((length, row))
    });
    let (length, row) = matched.max_by_key(|(length, _)| *length)?;
    let command = render();
    let lists = match row {
        Shards::Explicit(lists) => lists.iter().filter(|list| !list.is_empty()).cloned().collect_vec(),
        Shards::Adaptive(list) => {
            let options = list.iter().filter(|held| held.starts_with('-')).map(|held| option(held));
            let is_part = words.iter().map(|word| option(word)).any(|word| options.clone().any(|held| held == word));
            (!is_part).then_some(())?;
            let count = runs::shard_count(&ctx.paths, &project.name, &command, project.settings.max_sandboxes)
                .inspect_err(|error| output::note(format_args!("cannot estimate shards from run history: {error}")))
                .ok()??;
            let total = count.to_string();
            let part = |index: u32| {
                let index = index.to_string();
                list.iter().map(|word| word.replace("<index>", &index).replace("<count>", &total)).collect()
            };
            (1..=count).map(part).collect()
        }
    };
    (!lists.is_empty()).then(|| Split { trailing: words.len() - length, lists, call: Call { kind: "shards", command, project: Some(project.name.clone()), workspace: Some(workspace.key()) } })
}

fn option(word: &str) -> &str { word.split_once('=').map_or(word, |(name, _)| name) }

pub(super) fn run(ctx: &Context, split: &Split) -> Result<u8, AppError> {
    let (started, began, lists) = (Timestamp::now(), Instant::now(), &split.lists);
    let since = runs::rfc3339(system::milliseconds(started));
    let argv = env::args_os().collect_vec();
    let (before, tail) = argv.split_at(argv.len() - split.trailing);
    let (program, head) = (&before[0], &before[1..]);
    let interrupts = crate::signals::install()?;
    let spawn = |shard: &str, list: &[String]| {
        let mut command = Command::new(program);
        command.args(head).args(list).args(tail).env(SHARD_ENV, shard).env(READ_ENV, "1").stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::piped());
        Group::spawn(command, Duration::ZERO)
    };
    let launch = async |(index, list): (usize, &[String])| {
        let shard = format!("{}/{}", index + 1, lists.len());
        let exit_code = execute(&shard, ctx.out, &interrupts, || spawn(&shard, list)).await.inspect_err(|error| output::note(format_args!("shard {shard}: {error}"))).ok().flatten();
        Outcome { shard, exit_code }
    };
    let shards = Handle::current().block_on(join_all(lists.iter().map(Vec::as_slice).enumerate().map(launch)));
    let highest = shards.iter().map(|shard| shard.exit_code).try_fold(0, |highest, exit_code| exit_code.map(|exit_code| exit_code.max(highest)));
    let exit_code = interrupts.exit_status().or(highest).unwrap_or(EXIT_TOOL_FAILURE);
    let written = runs::shard_seconds(&ctx.paths, &since, shards.len());
    let elapsed = began.elapsed();
    let command_seconds = written.as_ref().ok().copied().flatten();
    let recorded = written
        .map_err(TransferError::io("reading the shards' run records"))
        .and_then(|timing| runs::append(&ctx.paths, &Ended { at: since, call: &split.call, shards: shards.len(), command_seconds: timing, exit_code, seconds: elapsed.into() }));
    recorded.unwrap_or_else(|error| output::note(format_args!("warning: could not record the split: {error}")));
    telemetry::emit_shards(&split.call, shards.len(), command_seconds.map(Seconds::value), exit_code, elapsed, started);
    match ctx.out {
        Output::Json | Output::Frames => Stream::new(true).result(Finished { kind: "run", exit_code, shards }),
        Output::Text => {
            let failed = shards.iter().filter(|ended| ended.exit_code != Some(0));
            let count = failed.clone().count();
            let listed = failed.format_with(", ", |ended, print| match ended.exit_code {
                Some(code) => print(&format_args!("[{}] exit {code}", ended.shard)),
                None => print(&format_args!("[{}] no result", ended.shard)),
            });
            match count {
                0 => output::note(format_args!("{0} of {0} shards passed", shards.len())),
                count => output::note(format_args!("{count} of {} shards failed: {listed}", shards.len())),
            }
        }
    }
    Ok(exit_code)
}

async fn execute(shard: &str, mode: Output, interrupts: &Interrupts, start: impl Fn() -> io::Result<Group>) -> io::Result<Option<u8>> {
    let mut group = start().or_else(|error| match interrupts.exit_status() {
        Some(_) => Err(error),
        None => {
            output::note(format_args!("could not start shard {shard} ({error}), trying again"));
            start()
        }
    })?;
    let (stdout, stderr) = (group.stdout().take(), group.stderr().take());
    let prefix = format!("[{shard}] ");
    let terminal = (!mode.is_json()).then_some(prefix.as_str());
    let relayed = async { tokio::join!(relay(stdout, || io::stdout().lock(), terminal), relay(stderr, || io::stderr().lock(), Some(&prefix))) };
    let (status, reading) = group.reap(Duration::from_mins(10), interrupts.raised().map(|_| Duration::ZERO), relayed).await?;
    reading.into_iter().flat_map(<[_; 2]>::from).filter_map(Result::err).for_each(|error| output::note(format_args!("shard {shard} output: {error}")));
    Ok(status.code().and_then(i32::checked_cast::<u8>))
}

async fn relay<W>(from: Option<impl AsyncRead + Unpin>, lock: impl Fn() -> W, prefix: Option<&str>) -> io::Result<()>
where W: Write {
    FramedRead::new(from.ok_or(io::ErrorKind::BrokenPipe)?, AnyDelimiterCodec::new(vec![b'\n'], Vec::new()))
        .map_err(io::Error::other)
        .try_for_each(|line| {
            let mut to = lock();
            let label = prefix.map(|text| to.write_all(text.as_bytes())).transpose();
            future::ready(label.and_then(|_| to.write_all(&line)).and_then(|()| to.write_all(b"\n")).and_then(|()| to.flush()))
        })
        .await
}
