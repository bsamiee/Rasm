use core::fmt::{self, Display};
use core::time::Duration;
use std::collections::BTreeMap;
use std::process::Stdio;

use futures::future::{JoinAll, OptionFuture};
use itertools::{Either, Itertools as _};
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

impl Row<'_> {
    fn display(&self, now: u64) -> impl Display {
        fmt::from_fn(move |formatter| {
            let Self { member: status, environment_warning, base_warning } = self;
            let MemberStatus { member, services, leases, this_workspace, .. } = status;
            let state = <&str>::from(status.state);
            let marker = match this_workspace {
                true => '*',
                false => ' ',
            };
            write!(formatter, "{marker} {:<20} {:<12} {state:<9}", member.name, member.id.as_deref().unwrap_or("-"))?;
            status
                .hydration
                .filter(|_| matches!(status.state, MemberState::Recorded(SandboxState::Running)))
                .map(|hydration| {
                    status.health.filter(|&health| health == Health::Degraded).map(|_| formatter.write_str(" tunnel degraded")).transpose()?;
                    write!(formatter, " files {hydration} auto-stop {}", stop_deadline(status.auto_stop_at))
                })
                .transpose()?;
            member.owner().map(|owner| write!(formatter, " for {owner}")).transpose()?;
            [environment_warning.as_deref(), base_warning.as_deref()].into_iter().flatten().try_for_each(|warning| write!(formatter, "  {warning}"))?;
            used(formatter, leases, member.last_used_at, now)?;
            services.iter().try_for_each(|service| match service {
                ServiceState { name, ready: true, .. } => write!(formatter, "\n  {name}: ready"),
                ServiceState { name, ready: false, .. } => write!(formatter, "\n  {name}: down"),
            })?;
            leases.iter().filter_map(|lease| Some((lease, lease.service.as_ref().filter(|service| service.started)?))).try_for_each(|(lease, service)| {
                let kind = match lease.kind {
                    LeaseKind::Serve => "serve",
                    LeaseKind::Run | LeaseKind::Session => "forward",
                };
                write!(formatter, "\n  {kind} (pid {}): {} {}", lease.pid, lease.label, service.forwards.iter().map(|forward| &forward.url).format(" "))
            })?;
            status.broken.map_or(Ok(()), |reason| write!(formatter, "\n  broken: {reason}; the next command takes another"))
        })
    }
}

#[derive(Serialize)]
struct Untracked<'state> {
    id: &'state str,
    name: Option<&'state str>,
    state: &'static str,
}

#[derive(Serialize)]
#[serde(remote = "Member")]
struct Membership {
    name: String,
    id: Option<String>,
    role: Role,
    bringing_up: Option<BringingUp>,
    created_at: u64,
    last_used_at: u64,
}

#[derive(Serialize)]
pub(super) struct MemberStatus<'state> {
    #[serde(flatten, with = "Membership")]
    member: &'state Member,
    affinity: Option<&'state str>,
    state: MemberState,
    services: &'state [ServiceState],
    hydration: Option<Hydration>,
    health: Option<Health>,
    health_reason: Option<&'state str>,
    size: Option<MachineSize>,
    auto_stop_at: Option<Timestamp>,
    leases: Vec<&'state Lease>,
    this_workspace: bool,
    ssh: Option<Ssh<'state>>,
    broken: Option<&'state str>,
}

impl<'state> MemberStatus<'state> {
    pub(super) fn of(paths: &Paths, member: &'state Member, sandbox: Option<&'state Sandbox>, services: Option<&'state [ServiceState]>, workspace: &str) -> Self {
        let ssh = member.id.as_deref().map(|id| {
            let path = paths.ssh_config_file(id);
            Ssh {
                configured: fs_err::exists(&path).inspect_err(|error| output::note(format_args!("cannot read SSH configuration: {error}"))).unwrap_or_default(),
                host_alias: id,
                config: path.display().to_string(),
            }
        });
        Self {
            member,
            affinity: member.owner(),
            state: match (sandbox, &member.id) {
                (Some(seen), _) => MemberState::Recorded(seen.state),
                (None, Some(_)) => MemberState::Gone,
                (None, None) => MemberState::Pending,
            },
            services: services.unwrap_or(&member.services),
            hydration: sandbox.map(|seen| seen.hydration),
            health: sandbox.and_then(|seen| seen.health),
            health_reason: sandbox.and_then(|seen| seen.health_reason.as_deref()),
            size: sandbox.and_then(|seen| seen.size),
            auto_stop_at: sandbox.and_then(|seen| seen.auto_stop_at),
            leases: member.live_leases().collect(),
            this_workspace: member.owner() == Some(workspace),
            ssh,
            broken: member.broken.as_ref().map(|broken| broken.reason.as_str()),
        }
    }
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
struct Ssh<'state> {
    configured: bool,
    host_alias: &'state str,
    config: String,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn run(ctx: &Context) -> Result<u8, AppError> {
    let pool = Pool::open(ctx)?;
    let (project, workspace) = (pool.project.name.as_str(), pool.workspace.key());
    let mut listed: BTreeMap<String, Sandbox> =
        wait::retry(|| pool.provider.sandboxes([(LABEL_PROJECT, project)], None).filter_ok(Sandbox::owned).map_ok(|sandbox| (sandbox.id.clone(), sandbox)).collect())?;
    let latest = env::expected_version(&pool).inspect_err(|error| output::note(format_args!("cannot verify latest environment version: {error}"))).ok().flatten();
    let held = pool.store.load()?;
    let mut fetch = |id: &str| listed.remove(id).map_or_else(|| wait::retry(|| pool.provider.get(id)).map(|sandbox| sandbox.filter(Sandbox::owned)), |sandbox| Ok(Some(sandbox)));
    let observe = async |member, sandbox: Option<Sandbox>| {
        let read = services(&ctx.paths, member, sandbox.as_ref()).await?;
        let environment = sandbox.as_ref().map(ObservedEnvironment::from);
        Ok::<_, CommandError>((member, environment, sandbox, read))
    };
    let probes = held.members.iter().map(|member| member.id.as_deref().map(&mut fetch).transpose().map(|sandbox| observe(member, sandbox.flatten()))).collect::<Result<JoinAll<_>, _>>()?;
    let members = Handle::current().block_on(probes).into_iter().collect::<Result<Vec<_>, _>>()?;
    let mut learned = members
        .iter()
        .filter_map(|(member, environment, _, read)| {
            let pin = environment.as_ref().filter(|next| member.environment.as_ref() != Some(next));
            let services = read.as_ref().filter(|&next| next != &member.services);
            let record = move |stored: &mut Member| {
                pin.filter(|_| stored.environment == member.environment).into_iter().for_each(|pin| stored.environment = Some(pin.clone()));
                services.filter(|_| stored.service_spec == member.service_spec && stored.services == member.services).into_iter().for_each(|reported| stored.services.clone_from(reported));
            };
            (pin.is_some() || services.is_some()).then_some((member.id.as_deref()?, record))
        })
        .peekable();
    let changed = learned.peek().is_some();
    let remember = |state: &mut ProjectState| learned.for_each(|(id, record)| state.find_mut(id).into_iter().for_each(record));
    changed.then(|| pool.store.update(remember)).transpose()?;
    let rows = members.iter().map(|(member, observed, sandbox, services)| {
        let expected = member.role.environment(&pool.project.config).name;
        let version = latest.filter(|_| member.role == Role::Pool);
        Row {
            member: MemberStatus::of(&ctx.paths, member, sandbox.as_ref(), services.as_deref(), &workspace),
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

pub(super) fn stop_deadline(deadline: Option<Timestamp>) -> impl Display { deadline.map_or(Either::Left("off"), Either::Right) }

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
    let probe = sandbox.filter(|remote| remote.state == SandboxState::Running).zip(member.service_spec.as_ref()).map(|(running, spec)| {
        let script = remote_invocation(&spec.checkout, &member.name, &["service".to_owned(), format!("spec={}", spec.hash)]);
        let command = transport::sandbox(paths, &running.id).script(Multiplexing::Shared, &script);
        capture_async(command.into(), Stdio::piped(), &[], Duration::from_secs(5))
    });
    let warn = |error: &std::io::Error| output::note(format_args!("cannot read services on {}: {error}", member.name));
    OptionFuture::from(probe)
        .await
        .and_then(|read| read.inspect_err(warn).ok().flatten())
        .filter(|answer| answer.status.success())
        .map(|answer| output::decode(&answer.stdout).map_err(CommandError::ServiceFailed))
        .transpose()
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
        let remaining = match (starts.peek(), account.starts.is_some_and(rasm_boat::account::StartUsage::is_unlimited)) {
            (Some(_), _) => Either::Left(starts.format_with(", ", |(name, window), print| print(&format_args!("{} of {} a {name}", window.remaining, window.limit)))),
            (None, true) => Either::Right("unlimited"),
            (None, false) => Either::Right("unavailable"),
        };
        output::text(format_args!("account: {} of at most {} sandboxes running; starts left: {remaining}", account.running, account.max_running));
    });
}
