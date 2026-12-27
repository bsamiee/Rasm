use core::iter;
use core::num::NonZero;
use core::time::Duration;
use std::collections::{BTreeMap, HashSet};
use std::env;
use std::error::Report;
use std::ffi::OsString;
use std::io::{self, Write as _};
use std::os::unix::process::parent_id;
use std::sync::LazyLock;

use gix_hash::ObjectId;
use jiff::Timestamp;
use rasm_boat::account::WindowUsage;
use rasm_telemetry::rotation::{RotatingFile, Rotation};
use serde::{Deserialize, Serialize};
use serde_with::{DisplayFromStr, serde_as};

use crate::output::Seconds;
use crate::paths::Paths;
use crate::runner::Resources;
use crate::state::{Member, Start};
use crate::sync::{Caller, PackRoute};
use crate::transport::TransferError;

// --- [VALUES] --------------------------------------------------------------------------

pub(crate) const SHARD_ENV: &str = "NAVGAN_SHARD";
const KEPT: Rotation = Rotation { bytes: NonZero::new(16 << 20), age: None, files: NonZero::new(1) };

// --- [TYPES] ---------------------------------------------------------------------------

#[serde_with::skip_serializing_none]
#[derive(Serialize)]
struct Line<'record, T> {
    #[serde(flatten)]
    record: &'record T,
    shard: Option<&'record str>,
    split: Option<u32>,
}

#[derive(Default, Serialize)]
pub(crate) struct Call {
    pub(crate) kind: &'static str,
    pub(crate) command: String,
    pub(crate) project: Option<String>,
    pub(crate) workspace: Option<String>,
}

#[derive(Serialize)]
pub(crate) struct Local {
    pub(crate) at: String,
    #[serde(flatten)]
    pub(crate) call: Call,
    pub(crate) exit_code: Option<u8>,
    pub(crate) seconds: Seconds,
}

#[derive(Debug, Serialize)]
pub(crate) struct StepRun {
    pub(crate) seconds: Seconds,
    pub(crate) why: Option<String>,
}

#[serde_as]
#[derive(Default, Serialize)]
pub(crate) struct Record {
    pub(crate) at: String,
    #[serde(flatten)]
    pub(crate) call: Call,
    #[serde(flatten)]
    pub(crate) caller: Caller,
    pub(crate) commit: Option<String>,
    pub(crate) passed_env: Vec<String>,
    pub(crate) git_identity: Option<bool>,
    pub(crate) github_token: Option<bool>,
    #[serde_as(as = "Option<DisplayFromStr>")]
    pub(crate) tree: Option<ObjectId>,
    pub(crate) repeats: Option<usize>,
    #[serde(flatten, with = "crate::runs::seconds")]
    pub(crate) phases: Phases,
    pub(crate) steps: BTreeMap<String, StepRun>,
    pub(crate) cpu_model: Option<String>,
    pub(crate) listening: Vec<u16>,
    #[serde(flatten)]
    pub(crate) sandbox: Option<Allocation>,
    #[serde(flatten)]
    pub(crate) end: Option<End>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) hand_back: Option<String>,
    pub(crate) exit_code: Option<i32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) error: Option<&'static str>,
    pub(crate) seconds: Seconds,
}

serde_with::with_suffix!(pub(crate) seconds "_seconds");

#[derive(Clone, Copy, Default, Serialize)]
pub(crate) struct Phases {
    pub(crate) load: Seconds,
    pub(crate) waited: Seconds,
    pub(crate) connect: Seconds,
    pub(crate) snapshot: Seconds,
    pub(crate) transfer: Seconds,
    pub(crate) blocked: Seconds,
    pub(crate) apply: Seconds,
    pub(crate) steps: Seconds,
    pub(crate) launch: Seconds,
}

#[derive(Serialize)]
pub(crate) struct Allocation {
    pub(crate) member: String,
    pub(crate) sandbox: String,
    pub(crate) acquired: &'static str,
    pub(crate) warm: bool,
    pub(crate) thread_mib_per_second: Option<u32>,
    pub(crate) slow_machine: Option<bool>,
    #[serde(flatten)]
    pub(crate) start: Started,
}

#[derive(Default, Serialize)]
pub(crate) struct Started {
    #[serde(rename = "started_member")]
    pub(crate) member: bool,
    pub(crate) paid_start: bool,
    pub(crate) start_seconds: Seconds,
    pub(crate) open_seconds: Seconds,
    pub(crate) prepare_seconds: Seconds,
}

impl From<&Start> for Started {
    fn from(value: &Start) -> Self {
        Self {
            member: true,
            paid_start: value.paid,
            start_seconds: Duration::from_millis(value.starting_ms).into(),
            open_seconds: Duration::from_millis(value.connecting_ms).into(),
            prepare_seconds: Duration::from_millis(value.preparing_ms).into(),
        }
    }
}

#[derive(Serialize)]
pub(crate) struct Supplied<'member> {
    pub(crate) at: String,
    pub(crate) kind: &'static str,
    pub(crate) project: &'member str,
    pub(crate) member: &'member str,
    pub(crate) sandbox: Option<&'member str>,
    pub(crate) workspace: Option<&'member str>,
    pub(crate) thread_mib_per_second: Option<u32>,
    #[serde(flatten)]
    pub(crate) start: Started,
    pub(crate) steps: BTreeMap<String, StepRun>,
    pub(crate) starts_day_used: Option<u64>,
    pub(crate) starts_day_limit: Option<u64>,
    pub(crate) seconds: Seconds,
    pub(crate) error: Option<String>,
}

impl<'member> Supplied<'member> {
    pub(crate) fn of(at: u64, project: &'member str, member: &'member Member, took: Duration, error: Option<String>, day: Option<WindowUsage>) -> Self {
        Self {
            at: rfc3339(at),
            kind: "supply",
            project,
            member: &member.name,
            sandbox: member.id.as_deref(),
            workspace: member.affinity.as_deref(),
            thread_mib_per_second: member.thread_mib_per_second,
            start: member.start.as_ref().filter(|start| start.at >= at).map_or_default(Started::from),
            steps: BTreeMap::new(),
            starts_day_used: day.map(|day| day.used),
            starts_day_limit: day.map(|day| day.limit),
            seconds: took.into(),
            error,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, strum::IntoStaticStr)]
#[serde(rename_all = "snake_case")]
#[strum(serialize_all = "snake_case", const_into_str)]
pub(crate) enum Removal {
    Stopped,
    Broken,
    Unrecorded,
    StartFailed,
    Builder,
    Rm,
    Unneeded,
}

#[derive(Serialize)]
pub(crate) struct Removed<'member> {
    pub(crate) at: String,
    pub(crate) kind: &'static str,
    pub(crate) project: &'member str,
    pub(crate) member: &'member str,
    pub(crate) sandbox: Option<&'member str>,
    pub(crate) reason: Removal,
    pub(crate) commands: usize,
    pub(crate) age_seconds: u64,
}

impl<'member> Removed<'member> {
    pub(crate) fn of(project: &'member str, member: &'member Member, reason: Removal, now: u64) -> Self {
        Self {
            at: rfc3339(now),
            kind: "removal",
            project,
            member: &member.name,
            sandbox: member.id.as_deref(),
            reason,
            commands: member.commands,
            age_seconds: now.saturating_sub(member.created_at) / 1000,
        }
    }
}

#[derive(Serialize)]
pub(crate) struct End {
    #[serde(flatten)]
    pub(crate) outcome: Outcome,
    pub(crate) pack_bytes: u64,
    pub(crate) pack_route: PackRoute,
    pub(crate) copy_back: &'static str,
}

#[derive(Serialize)]
pub(crate) struct Outcome {
    pub(crate) cancelled: bool,
    pub(crate) retried: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) reattached: Option<bool>,
    pub(crate) prep_seconds: Option<Seconds>,
    pub(crate) failed_step: Option<String>,
    pub(crate) cpu_steal_percent: Option<u8>,
    pub(crate) resources: Resources,
    #[serde(flatten)]
    pub(crate) served: Option<Served>,
}

#[derive(Serialize)]
pub(crate) struct Served {
    pub(crate) capped: bool,
    pub(crate) ready_seconds: Option<Seconds>,
}

impl Record {
    pub(crate) fn count_repeats(&self, paths: &Paths) -> io::Result<Option<usize>> {
        self.tree
            .map(|tree| tree.to_string())
            .zip(self.call.workspace.as_deref())
            .map(|(tree, workspace)| {
                past(paths, &tree, |record| {
                    (record.tree.as_ref() == Some(&tree) && record.workspace.as_deref() == Some(workspace) && record.command.as_ref() == Some(&self.call.command)).then_some(())
                })
                .map(|records| records.len())
            })
            .transpose()
    }
}

#[derive(Clone, Copy, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "snake_case")]
enum Kind {
    Run,
    Serve,
    Shards,
    Supply,
    Removal,
    #[serde(other)]
    Other,
}

#[derive(Deserialize)]
pub(crate) struct HistoryEntry {
    at: Option<String>,
    project: Option<String>,
    split: Option<u32>,
    exit_code: Option<i32>,
    seconds: Option<f64>,
    prep_seconds: Option<f64>,
    command_seconds: Option<f64>,
    shards: Option<u64>,
    command: Option<String>,
    pub(crate) workspace: Option<String>,
    tree: Option<String>,
    kind: Kind,
    sandbox: Option<String>,
    shard: Option<String>,
    error: Option<String>,
    cancelled: Option<bool>,
    started_member: Option<bool>,
    start_seconds: Option<f64>,
    open_seconds: Option<f64>,
    prepare_seconds: Option<f64>,
}

impl HistoryEntry {
    pub(crate) fn ran_on(&self, id: &str) -> bool {
        match self.kind {
            Kind::Run | Kind::Serve => self.sandbox.as_deref() == Some(id) && self.prep_seconds.is_some(),
            Kind::Shards | Kind::Supply | Kind::Removal | Kind::Other => false,
        }
    }

    pub(crate) fn removed(&self, id: &str) -> bool { self.kind == Kind::Removal && self.sandbox.as_deref() == Some(id) }

    fn command_duration(&self) -> Option<f64> { Some(self.seconds? - self.prep_seconds?) }

    fn start_duration(&self) -> Option<f64> {
        (self.kind == Kind::Supply && self.started_member == Some(true) && self.error.is_none()).then_some(())?;
        [self.start_seconds, self.open_seconds, self.prepare_seconds].into_iter().sum()
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn shard() -> io::Result<Option<&'static str>> {
    static SHARD: LazyLock<Option<OsString>> = LazyLock::new(|| env::var_os(SHARD_ENV));
    SHARD.as_ref().map(|value| value.to_str().ok_or_else(|| io::Error::new(io::ErrorKind::InvalidData, value.display().to_string()))).transpose()
}

pub(crate) fn append(paths: &Paths, record: &impl Serialize) -> Result<(), TransferError> {
    let written = || {
        let shard = shard()?;
        let split = shard.map(|_| parent_id());
        let mut line = serde_json::to_vec(&Line { record, shard, split })?;
        line.push(b'\n');
        RotatingFile::open(paths.runs_file().try_into().map_err(io::Error::other)?, KEPT)?.write_all(&line)
    };
    written().map_err(TransferError::io("writing the run record"))
}

pub(crate) fn past<T>(paths: &Paths, naming: &str, mut select: impl FnMut(HistoryEntry) -> Option<T>) -> io::Result<Vec<T>> {
    KEPT.matching_lines(&paths.runs_file(), naming.as_bytes(), |line| match crate::output::decode(line) {
        Ok(record) => select(record),
        Err(error) => {
            tracing::debug!(error = %Report::new(&error), "skipping an unreadable run record");
            None
        }
    })
}

pub(crate) fn shard_seconds(paths: &Paths, since: &str, count: usize) -> io::Result<Option<Seconds>> {
    let parent = std::process::id();
    past(paths, &format!("\"split\":{parent}"), |part| {
        (part.split == Some(parent) && part.exit_code.is_some() && part.at.as_deref() >= Some(since)).then_some(())?;
        part.command_duration()
    })
    .map(|durations| (durations.len() == count).then(|| durations.into_iter().sum::<f64>().into()))
}

pub(crate) fn shard_count(paths: &Paths, project: &str, command: &str, limit: u32) -> io::Result<Option<u32>> {
    let words = worded(command).filter(|_| limit > 1);
    let (mut prepare, mut start) = (Vec::new(), Vec::new());
    let (mut whole, mut split) = (None, None);
    let mut order = 0..;
    let select = |record: HistoryEntry| {
        (record.project.as_deref() == Some(project)).then_some(())?;
        let complete = record.kind == Kind::Run && record.cancelled == Some(false) && record.exit_code.is_some();
        start.extend(record.start_duration());
        prepare.extend(record.prep_seconds.filter(|_| complete && record.started_member == Some(true) && record.error.is_none()));
        let slot: &mut Option<((u128, u128), usize, HistoryEntry)> = (complete && record.shard.is_none() && record.command_duration().is_some())
            .then_some(&mut whole)
            .or_else(|| (record.kind == Kind::Shards && record.shards > Some(1)).then_some(&mut split))?;
        let prior = record.command.as_deref()?;
        let (shared, all) = (prior == command).then_some((1, 1)).or_else(|| overlap(words.as_ref()?, &worded(prior)?))?;
        let position = order.next()?;
        slot.as_ref().is_none_or(|&((held, total), ..)| shared * total > held * all).then(|| *slot = Some(((shared, all), position, record)));
        None
    };
    words.as_ref().map(|_| past::<()>(paths, project, select)).transpose()?;
    let affordable = |shared, startup| {
        let (count, _) = iter::successors(Some((1, limit)), |&(low, high)| {
            (low < high).then_some(())?;
            let candidate = low.midpoint(high) + 1;
            let cost = f64::from(candidate) * f64::from(candidate - 1) * startup;
            Some(match cost {
                paid if paid <= shared => (candidate, high),
                _ => (low, candidate - 1),
            })
        })
        .last()?;
        (count > 1).then_some(count)
    };
    Ok((|| {
        let (_, at, last) = whole?;
        let work = last.command_duration()?;
        split.as_ref().and_then(|(_, _, ended)| ended.seconds).is_none_or(|wall| wall < work).then_some(())?;
        let mut samples = [prepare, start].into_iter().find(|samples| !samples.is_empty())?;
        let middle = samples.len() / 2;
        let startup = *samples.select_nth_unstable_by(middle, f64::total_cmp).1;
        let repeated = split.as_ref().and_then(|(_, _, ended)| ended.command_seconds.zip(ended.shards)).map_or(0.0, |(summed, shards)| (summed - work).max(0.0) / (shards as f64 - 1.0));
        let unsplit = split.filter(|(_, then, _)| *then < at).and_then(|(_, _, ended)| ended.command_seconds).map_or(work, |summed| summed.min(work));
        affordable(unsplit - repeated, startup)
    })())
}

fn worded(line: &str) -> Option<HashSet<String>> { shlex::split(line).map(|words| words.into_iter().collect()).filter(|words: &HashSet<_>| !words.is_empty()) }

fn overlap(words: &HashSet<String>, held: &HashSet<String>) -> Option<(u128, u128)> {
    let shared = words.intersection(held).count() as u128;
    let all = words.len() as u128 + held.len() as u128 - shared;
    (shared * 5 >= all * 4).then_some((shared, all))
}

pub(crate) fn rfc3339(ms: u64) -> String {
    let at = Timestamp::UNIX_EPOCH.checked_add(Duration::from_millis(ms)).unwrap_or_else(|error| {
        tracing::debug!(error = %Report::new(&error), ms, "timestamp exceeds the supported range");
        Timestamp::MAX
    });
    format!("{at:.0}")
}
