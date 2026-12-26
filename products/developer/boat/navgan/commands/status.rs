use core::fmt::{self, Display};
use core::time::Duration;
use std::collections::BTreeMap;
use std::process::Stdio;

use futures::future::join_all;
use itertools::Itertools as _;
use jiff::SignedDuration;
use rasm_boat::{Health, Hydration, Sandbox, SandboxState};
use rasm_processes::capture_async;
use rasm_ssh::Multiplexing;
use serde::Serialize;
use serde_json::Value;
use tokio::runtime::Handle;

use super::base::{Summary, summary};
use super::{CommandError, env};
use crate::errors::AppError;
use crate::paths::Paths;
use crate::pool::starts::{self, LimitsCache};
use crate::pool::{BUILDER_ENVIRONMENT, LABEL_PROJECT, Pool, wait};
use crate::runner::remote_invocation;
use crate::state::{BringingUp, Lease, LeaseKind, Member, ProjectState, Role};
use crate::{Context, base, output, provider, system, transport};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Serialize)]
struct Status<'state> {
    project: &'state str,
    workspace: &'state str,
    members: Vec<Row<'state>>,
    untracked: Vec<Untracked<'state>>,
    base: Summary,
    account: Option<LimitsCache>,
}

#[derive(Serialize)]
struct Row<'state> {
    #[serde(flatten)]
    member: MemberStatus<'state>,
    environment_warning: Option<String>,
    base_warning: Option<String>,
}

#[derive(Serialize)]
struct Untracked<'state> {
    id: &'state str,
    name: Option<&'state str>,
    state: &'static str,
}

#[derive(Serialize)]
pub(super) struct MemberStatus<'state> {
    name: &'state str,
    id: Option<&'state str>,
    role: Role,
    services: &'state [Value],
    state: MemberState,
    hydration: Option<Hydration>,
    health: Option<Health>,
    health_reason: Option<&'state str>,
    size: Option<&'state str>,
    affinity: Option<&'state str>,
    this_workspace: bool,
    auto_stop_at: Option<&'state str>,
    leases: Vec<&'state Lease>,
    bringing_up: Option<&'state BringingUp>,
    ssh: Option<Ssh>,
    created_at: u64,
    last_used_at: u64,
    broken: Option<&'state str>,
}

#[derive(Clone, Copy, Serialize)]
#[serde(into = "&'static str")]
enum MemberState {
    Recorded(SandboxState),
    Pending,
    Unknown,
}

impl From<MemberState> for &'static str {
    fn from(state: MemberState) -> Self {
        match state {
            MemberState::Recorded(state) => state.into(),
            MemberState::Pending => "pending",
            MemberState::Unknown => "unknown",
        }
    }
}

#[derive(Serialize)]
struct Ssh {
    configured: bool,
    host_alias: String,
    config: String,
}

impl<'state> MemberStatus<'state> {
    pub(super) fn of(paths: &Paths, member: &'state Member, sandbox: Option<&'state Sandbox>, workspace: &str) -> Self {
        Self {
            name: &member.name,
            id: member.id.as_deref(),
            role: member.role,
            services: &member.services,
            state: match (sandbox, &member.id) {
                (Some(sandbox), _) => MemberState::Recorded(sandbox.state),
                (None, Some(_)) => MemberState::Unknown,
                (None, None) => MemberState::Pending,
            },
            hydration: sandbox.map(|sandbox| sandbox.hydration),
            health: sandbox.and_then(|sandbox| sandbox.health),
            health_reason: sandbox.and_then(|sandbox| sandbox.health_reason.as_deref()),
            size: sandbox.and_then(|sandbox| sandbox.size.as_deref()),
            affinity: member.affinity.as_deref(),
            this_workspace: member.affinity.as_deref() == Some(workspace),
            auto_stop_at: sandbox.and_then(|sandbox| sandbox.auto_stop_at.as_deref()),
            leases: member.live_leases().collect(),
            bringing_up: member.bringing_up.as_ref(),
            ssh: member.id.as_deref().map(|id| {
                let target = transport::sandbox(paths, id);
                Ssh { configured: fs_err::exists(target.config()).unwrap_or_default(), host_alias: target.alias().to_owned(), config: target.config().display().to_string() }
            }),
            created_at: member.created_at,
            last_used_at: member.last_used_at,
            broken: member.broken.as_ref().map(|broken| broken.reason.as_str()),
        }
    }
}

impl Row<'_> {
    fn display(&self, now: u64) -> impl Display {
        fmt::from_fn(move |f| {
            let Self { member, environment_warning, base_warning } = self;
            let state = <&str>::from(member.state);
            write!(f, "{} {:<20} {:<12} {state:<9}", member.this_workspace.then_some("*").unwrap_or(" "), member.name, member.id.unwrap_or("-"))?;
            member
                .hydration
                .filter(|_| matches!(member.state, MemberState::Recorded(SandboxState::Running)))
                .map(|hydration| {
                    let tunnel = match member.health {
                        Some(Health::Degraded) => "tunnel degraded ",
                        _ => "",
                    };
                    write!(f, " {tunnel}files {hydration} auto-stop {}", member.auto_stop_at.unwrap_or("off"))
                })
                .transpose()?;
            member.affinity.map(|affinity| write!(f, " for {affinity}")).transpose()?;
            [environment_warning.as_deref(), base_warning.as_deref()].into_iter().flatten().try_for_each(|warning| write!(f, "  {warning}"))?;
            used(f, &member.leases, member.last_used_at, now)?;
            member.services.iter().try_for_each(|service| {
                let state = (service["ready"] == true).then_some("ready").unwrap_or("down");
                write!(f, "\n  {}: {state}", service["name"].as_str().unwrap_or("?"))
            })?;
            member.leases.iter().filter_map(|lease| Some((lease, lease.service.as_ref().filter(|service| service.started)?))).try_for_each(|(lease, service)| {
                let kind = match lease.kind {
                    LeaseKind::Serve => "serve",
                    LeaseKind::Run | LeaseKind::Session => "forward",
                };
                write!(f, "\n  {kind} (pid {}): {} {}", lease.pid, lease.label, service.forwards.iter().map(|forward| &forward.url).format(" "))
            })?;
            member.broken.map_or(Ok(()), |reason| write!(f, "\n  broken: {reason}; the next command takes another"))
        })
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn used(line: &mut fmt::Formatter<'_>, leases: &[&Lease], last_used_at: u64, now: u64) -> fmt::Result {
    match leases {
        [] => Ok(()),
        leases => write!(line, "  in use: {}", leases.iter().format_with(", ", |held, print| print(&format_args!("{} {:?} pid {}", held.kind.into_str(), held.label, held.pid)))),
    }?;
    match last_used_at {
        0 => line.write_str("  used never"),
        at => write!(line, "  used {:#} ago", SignedDuration::from_secs((now.saturating_sub(at) / 1000).cast_signed())),
    }
}

async fn services(paths: &Paths, project: &str, member: &Member, sandbox: Option<&Sandbox>) -> Result<Option<Vec<Value>>, CommandError> {
    let (Some(Sandbox { state: SandboxState::Running, id, .. }), Some(spec)) = (sandbox, &member.service_spec) else {
        return Ok(None);
    };
    let script = remote_invocation(Some(&spec.checkout), Some(&member.name), &["service".to_owned(), project.to_owned(), format!("spec={}", spec.hash)]);
    let mut command = transport::sandbox(paths, id).command(Multiplexing::Shared, ["-T"]);
    command.arg(script);
    capture_async(command.into(), Stdio::piped(), &[], Duration::from_secs(5))
        .await
        .ok()
        .flatten()
        .filter(|answer| answer.status.success())
        .map(|answer| serde_json::from_slice(&answer.stdout).map_err(CommandError::ServiceFailed))
        .transpose()
}

pub(crate) fn run(ctx: &Context) -> Result<u8, AppError> {
    let pool = Pool::open(ctx)?;
    let (project, workspace) = (pool.project.name.as_str(), pool.workspace.key());
    let mut listed: BTreeMap<String, Sandbox> = wait::retry(|| pool.provider.list(Some((LABEL_PROJECT, project))))?.into_iter().map(|sandbox| (sandbox.id.clone(), sandbox)).collect();
    let latest = env::expected_version(&pool).inspect_err(|error| output::note(format_args!("cannot verify latest environment version: {error}"))).ok().flatten();
    let held = pool.store.load()?;
    let found = held.members.iter().map(|stored| {
        let found = |id: &String| listed.remove(id).map_or_else(|| wait::retry(|| pool.provider.get(id)), Ok);
        Ok((stored, stored.id.as_ref().map(found).transpose()?))
    });
    let found = found.collect::<Result<Vec<_>, AppError>>()?;
    let reads = Handle::current().block_on(join_all(found.iter().map(|(stored, sandbox)| services(&ctx.paths, project, stored, sandbox.as_ref()))));
    let members = found.into_iter().zip(reads).map(|((stored, sandbox), read)| Ok((stored, sandbox, read?))).collect::<Result<Vec<_>, CommandError>>()?;
    let learned = members
        .iter()
        .filter(|(stored, sandbox, services)| {
            services.as_ref().is_some_and(|services| services != &stored.services) || sandbox.as_ref().is_some_and(|sandbox| stored.environment.as_ref() != Some(&sandbox.environment))
        })
        .collect_vec();
    let remember = |state: &mut ProjectState| {
        learned.iter().for_each(|(member, sandbox, services)| {
            member.id.as_deref().and_then(|id| state.find_mut(id)).into_iter().for_each(|stored| {
                sandbox.iter().for_each(|sandbox| stored.environment = Some(sandbox.environment.clone()));
                services.iter().filter(|_| stored.service_spec == member.service_spec).for_each(|services| stored.services.clone_from(services));
            });
        });
    };
    (!learned.is_empty()).then(|| pool.store.update(remember)).transpose()?;
    let rows = members.iter().map(|(member, sandbox, services)| {
        let stated = pool.project.config.sandbox.environment.as_deref();
        let (expected, version) = match member.role {
            Role::Builder => (stated.map(|_| BUILDER_ENVIRONMENT), None),
            Role::Pool => (stated, latest),
        };
        Row {
            member: MemberStatus { services: services.as_deref().unwrap_or(&member.services), ..MemberStatus::of(&ctx.paths, member, sandbox.as_ref(), &workspace) },
            environment_warning: sandbox.as_ref().and_then(|sandbox| provider::environment_warning(&sandbox.environment, expected, expected.and(version))),
            base_warning: base::member_warning(member, held.base_chosen.as_deref()),
        }
    });
    let (base, base_note) = summary(&pool.project, &pool.workspace, &held);
    let status = Status {
        project,
        workspace: &workspace,
        members: rows.collect(),
        untracked: listed.values().map(|sandbox| Untracked { id: &sandbox.id, name: sandbox.name.as_deref(), state: sandbox.state.into() }).collect(),
        base,
        account: starts::refresh(&pool.store, &pool.provider),
    };
    ctx.out.report(&status, || print(&status, base_note, system::now_ms()));
    Ok(0)
}

fn print(status: &Status<'_>, base_note: Option<String>, now: u64) {
    output::text(format_args!("project {}", status.project));
    match status.members.as_slice() {
        [] => output::text(concat!("no sandboxes; start one with `", env!("CARGO_PKG_NAME"), " start`")),
        members => members.iter().for_each(|row| output::text(row.display(now))),
    }
    status.untracked.iter().for_each(|Untracked { id, name, state }| output::text(format_args!("  untracked {} {id} {state}", name.unwrap_or("-"))));
    status.base.refresh.lines().chain(base_note).for_each(|line| output::text(line));
    status.base.definition_warning.iter().for_each(|warning| output::text(warning));
    status.account.iter().for_each(|account| {
        let windows = [("minute", account.minute), ("hour", account.hour), ("day", account.day)];
        let mut starts = windows.into_iter().filter_map(|(name, window)| window.map(|window| (name, window))).peekable();
        let report = fmt::from_fn(|f| write!(f, "account: {} of at most {} sandboxes running; starts left:", account.running, account.max_running));
        match starts.peek() {
            Some(_) => output::text(format_args!("{report} {}", starts.format_with(", ", |(name, window), print| print(&format_args!("{} of {} a {name}", window.remaining, window.limit))))),
            None => output::text(format_args!("{report} unlimited")),
        }
    });
}
