use core::num::NonZero;
use core::time::Duration;
use std::collections::{BTreeMap, HashSet};
use std::env;
use std::error::Report;
use std::io::{self, Write as _};
use std::os::unix::process::parent_id;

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

pub(crate) const SHARD_ENV: &str = "BOATPARTY_SHARD";
const KEPT: Rotation = Rotation { bytes: NonZero::new(16 << 20), age: None, files: NonZero::new(1) };

// --- [TYPES] ---------------------------------------------------------------------------

#[serde_with::skip_serializing_none]
#[derive(Serialize)]
struct Line<'record, T> {
    #[serde(flatten)]
    record: &'record T,
    shard: Option<String>,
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
                past(paths, &tree, |record| record.tree.as_ref() == Some(&tree) && record.workspace.as_deref() == Some(workspace) && record.command.as_ref() == Some(&self.call.command))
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
    pub(crate) at: Option<String>,
    pub(crate) project: Option<String>,
    pub(crate) split: Option<u32>,
    pub(crate) exit_code: Option<i32>,
    pub(crate) seconds: Option<f64>,
    prep_seconds: Option<f64>,
    pub(crate) command_seconds: Option<f64>,
    pub(crate) shards: Option<u64>,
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

    pub(crate) fn is_whole(&self) -> bool { self.kind == Kind::Run && self.shard.is_none() && self.cancelled == Some(false) && self.exit_code.is_some() }

    pub(crate) fn is_split(&self) -> bool { self.kind == Kind::Shards && self.shards > Some(1) }

    pub(crate) fn command_duration(&self) -> Option<f64> { Some(self.seconds? - self.prep_seconds?) }

    pub(crate) fn cold_preparation(&self) -> Option<f64> {
        self.prep_seconds.filter(|_| self.kind == Kind::Run && self.started_member == Some(true) && self.cancelled == Some(false) && self.exit_code.is_some() && self.error.is_none())
    }

    pub(crate) fn start_duration(&self) -> Option<f64> {
        (self.kind == Kind::Supply && self.started_member == Some(true) && self.error.is_none()).then_some(())?;
        [self.start_seconds, self.open_seconds, self.prepare_seconds].into_iter().sum()
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn append(paths: &Paths, record: &impl Serialize) -> Result<(), TransferError> {
    let written = || {
        let shard = env::var_os(SHARD_ENV).map(|value| value.into_string().map_err(|value| io::Error::new(io::ErrorKind::InvalidData, value.display().to_string()))).transpose()?;
        let split = shard.as_ref().map(|_| parent_id());
        let mut line = serde_json::to_vec(&Line { record, shard, split })?;
        line.push(b'\n');
        RotatingFile::open(paths.runs_file().try_into().map_err(io::Error::other)?, KEPT)?.write_all(&line)
    };
    written().map_err(TransferError::io("writing the run record"))
}

pub(crate) fn past(paths: &Paths, naming: &str, same: impl Fn(&HistoryEntry) -> bool) -> io::Result<Vec<HistoryEntry>> {
    KEPT.matching_lines(&paths.runs_file(), naming.as_bytes(), |line| match crate::output::decode(line) {
        Ok(record) => same(&record).then_some(record),
        Err(error) => {
            tracing::debug!(error = %Report::new(&error), "skipping an unreadable run record");
            None
        }
    })
}

pub(crate) fn closest<'past>(past: &'past [HistoryEntry], command: &str, kept: impl Fn(&HistoryEntry) -> bool) -> Option<(usize, &'past HistoryEntry)> {
    let words = worded(command)?;
    past.iter()
        .enumerate()
        .filter(|(_, record)| kept(record))
        .filter_map(|(at, record)| Some((overlap(&words, &worded(record.command.as_deref()?)?)?, at, record)))
        .max_by(|((shared, all), at, _), ((other, others), then, _)| (shared * others).cmp(&(other * all)).then(then.cmp(at)))
        .map(|(_, at, record)| (at, record))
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
