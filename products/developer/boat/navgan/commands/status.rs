use core::fmt::{self, Display};
use core::iter;
use core::time::Duration;
use std::collections::BTreeMap;
use std::process::Stdio;

use futures::future::join_all;
use itertools::Itertools as _;
use jiff::{SignedDuration, Timestamp};
use rasm_boat::lifecycle::{Health, Hydration};
use rasm_boat::{MachineSize, Sandbox, SandboxState};
use rasm_processes::capture_async;
use rasm_ssh::Multiplexing;
use serde::Serialize;
use tokio::runtime::Handle;

use super::base::{Summary, summary};
use super::{CommandError, env};
use crate::errors::AppError;
use crate::paths::Paths;
use crate::pool::starts::{self, LimitsCache};
use crate::pool::{LABEL_PROJECT, Pool, wait};
use crate::provider::ObservedEnvironment;
use crate::runner::remote_invocation;
use crate::state::{BringingUp, Lease, LeaseKind, Member, ProjectState, Role, ServiceState};
use crate::{Context, base, output, system, transport};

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
    services: &'state [ServiceState],
    state: MemberState,
    hydration: Option<Hydration>,
    health: Option<Health>,
    health_reason: Option<&'state str>,
    size: Option<MachineSize>,
    affinity: Option<&'state str>,
    this_workspace: bool,
    auto_stop_at: Option<Timestamp>,
    leases: Vec<&'state Lease>,
    bringing_up: Option<&'state BringingUp>,
    ssh: Option<Ssh>,
    created_at: u64,
    last_used_at: u64,
    broken: Option<&'state str>,
}

#[derive(Clone, Copy, Serialize, strum::IntoStaticStr)]
#[serde(into = "&'static str")]
#[strum(serialize_all = "lowercase")]
enum MemberState {
    #[strum(transparent)]
    Recorded(SandboxState),
    Pending,
    Gone,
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
                (None, Some(_)) => MemberState::Gone,
                (None, None) => MemberState::Pending,
            },
            hydration: sandbox.map(|sandbox| sandbox.hydration),
            health: sandbox.and_then(|sandbox| sandbox.health),
            health_reason: sandbox.and_then(|sandbox| sandbox.health_reason.as_deref()),
            size: sandbox.and_then(|sandbox| sandbox.size),
            affinity: member.affinity.as_deref(),
            this_workspace: member.affinity.as_deref() == Some(workspace),
            auto_stop_at: sandbox.and_then(|sandbox| sandbox.auto_stop_at),
            leases: member.live_leases().collect(),
            bringing_up: member.bringing_up.as_ref(),
            ssh: member.id.as_deref().map(|id| {
                let target = transport::sandbox(paths, id);
                Ssh {
                    configured: fs_err::exists(target.config()).inspect_err(|error| output::note(format_args!("cannot read SSH configuration: {error}"))).is_ok_and(core::convert::identity),
                    host_alias: target.alias().to_owned(),
                    config: target.config().display().to_string(),
                }
            }),
            created_at: member.created_at,
            last_used_at: member.last_used_at,
            broken: member.broken.as_ref().map(|broken| broken.reason.as_str()),
        }
    }
}

impl Row<'_> {
    fn display(&self, now: u64) -> impl Display {
        fmt::from_fn(move |formatter| {
            let Self { member, environment_warning, base_warning } = self;
            let state = <&str>::from(member.state);
            let marker = match member {
                MemberStatus { this_workspace: true, .. } => '*',
                MemberStatus { this_workspace: false, .. } => ' ',
            };
            write!(formatter, "{marker} {:<20} {:<12} {state:<9}", member.name, member.id.unwrap_or("-"))?;
            member
                .hydration
                .filter(|_| matches!(member.state, MemberState::Recorded(SandboxState::Running)))
                .map(|hydration| {
                    let tunnel = match member.health {
                        Some(Health::Degraded) => "tunnel degraded ",
                        Some(Health::Ok | Health::Unknown) | None => "",
                    };
                    write!(formatter, " {tunnel}files {hydration} auto-stop ")?;
                    match member.auto_stop_at {
                        Some(at) => at.fmt(formatter),
                        None => formatter.write_str("off"),
                    }
                })
                .transpose()?;
            member.affinity.map(|affinity| write!(formatter, " for {affinity}")).transpose()?;
            [environment_warning.as_deref(), base_warning.as_deref()].into_iter().flatten().try_for_each(|warning| write!(formatter, "  {warning}"))?;
            used(formatter, &member.leases, member.last_used_at, now)?;
            member.services.iter().try_for_each(|service| match service {
                ServiceState { name, ready: true, .. } => write!(formatter, "\n  {name}: ready"),
                ServiceState { name, ready: false, .. } => write!(formatter, "\n  {name}: down"),
            })?;
            member.leases.iter().filter_map(|lease| Some((lease, lease.service.as_ref().filter(|service| service.started)?))).try_for_each(|(lease, service)| {
                let kind = match lease.kind {
                    LeaseKind::Serve => "serve",
                    LeaseKind::Run | LeaseKind::Session => "forward",
                };
                write!(formatter, "\n  {kind} (pid {}): {} {}", lease.pid, lease.label, service.forwards.iter().map(|forward| &forward.url).format(" "))
            })?;
            member.broken.map_or(Ok(()), |reason| write!(formatter, "\n  broken: {reason}; the next command takes another"))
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

async fn services(paths: &Paths, member: &Member, sandbox: Option<&Sandbox>) -> Result<Option<Vec<ServiceState>>, CommandError> {
    match sandbox.filter(|remote| remote.state == SandboxState::Running).zip(member.service_spec.as_ref()) {
        Some((running, spec)) => {
            let script = remote_invocation(&spec.checkout, &member.name, &["service".to_owned(), format!("spec={}", spec.hash)]);
            let command = transport::sandbox(paths, &running.id).script(Multiplexing::Shared, &script);
            match capture_async(command.into(), Stdio::piped(), &[], Duration::from_secs(5)).await {
                Ok(Some(answer)) if answer.status.success() => output::decode(&answer.stdout).map(Some).map_err(CommandError::ServiceFailed),
                Ok(_) => Ok(None),
                Err(error) => {
                    output::note(format_args!("cannot read services on {}: {error}", member.name));
                    Ok(None)
                }
            }
        }
        None => Ok(None),
    }
}

pub(crate) fn run(ctx: &Context) -> Result<u8, AppError> {
    let pool = Pool::open(ctx)?;
    let (project, workspace) = (pool.project.name.as_str(), pool.workspace.key());
    let mut listed: BTreeMap<String, Sandbox> =
        wait::retry(|| pool.provider.sandboxes([(LABEL_PROJECT, project)], None).filter_ok(Sandbox::owned).map_ok(|sandbox| (sandbox.id.clone(), sandbox)).collect())?;
    let latest = env::expected_version(&pool).inspect_err(|error| output::note(format_args!("cannot verify latest environment version: {error}"))).ok().flatten();
    let held = pool.store.load()?;
    let mut fetch = |id: &str| listed.remove(id).map_or_else(|| wait::retry(|| pool.provider.get(id)).map(|sandbox| sandbox.filter(Sandbox::owned)), |sandbox| Ok(Some(sandbox)));
    let found = held.members.iter().map(|stored| Ok((stored, stored.id.as_deref().map(&mut fetch).transpose()?.flatten()))).collect::<Result<Vec<_>, AppError>>()?;
    let reads = Handle::current().block_on(join_all(found.iter().map(|(stored, sandbox)| services(&ctx.paths, stored, sandbox.as_ref()))));
    let members = iter::zip(found, reads).map(|((stored, sandbox), read)| Ok((stored, sandbox.as_ref().map(ObservedEnvironment::from), sandbox, read?))).collect::<Result<Vec<_>, CommandError>>()?;
    let learned = members
        .iter()
        .filter_map(|(member, observed, _, services)| {
            let environment = observed.as_ref().filter(|next| member.environment.as_ref() != Some(next));
            let changes = services.as_ref().filter(|&next| next != &member.services);
            let apply = move |stored: &mut Member| {
                environment.into_iter().for_each(|pin| stored.environment = Some(pin.clone()));
                changes.filter(|_| stored.service_spec == member.service_spec).into_iter().for_each(|reported| stored.services.clone_from(reported));
            };
            (environment.is_some() || changes.is_some()).then_some((member.id.as_deref()?, apply))
        })
        .collect_vec();
    let remember = |state: &mut ProjectState| learned.iter().for_each(|(id, apply)| state.find_mut(id).into_iter().for_each(apply));
    (!learned.is_empty()).then(|| pool.store.update(remember)).transpose()?;
    let rows = members.iter().map(|(member, observed, sandbox, services)| {
        let stated = pool.project.config.sandbox.environment.as_deref();
        let expected = member.role.environment(stated).name;
        let version = (member.role == Role::Pool).then_some(latest).flatten();
        Row {
            member: MemberStatus { services: services.as_deref().unwrap_or(&member.services), ..MemberStatus::of(&ctx.paths, member, sandbox.as_ref(), &workspace) },
            environment_warning: observed.as_ref().and_then(|environment| environment.warning(expected, version)),
            base_warning: base::member_warning(member, held.base_chosen.as_deref()),
        }
    });
    let (base, base_note) = summary(&pool.project, &pool.workspace, &held)?;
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
    status.base.refresh.lines().chain(base_note).for_each(output::text);
    status.base.definition_warning.iter().for_each(output::text);
    status.account.iter().for_each(|account| {
        let mut starts = account.starts.into_iter().flat_map(rasm_boat::account::StartUsage::windows).peekable();
        let report = fmt::from_fn(|formatter| write!(formatter, "account: {} of at most {} sandboxes running; starts left:", account.running, account.max_running));
        match (starts.peek(), account.starts.is_some_and(rasm_boat::account::StartUsage::is_unlimited)) {
            (Some(_), _) => output::text(format_args!("{report} {}", starts.format_with(", ", |(name, window), print| print(&format_args!("{} of {} a {name}", window.remaining, window.limit))))),
            (None, true) => output::text(format_args!("{report} unlimited")),
            (None, false) => output::text(format_args!("{report} unavailable")),
        }
    });
}
