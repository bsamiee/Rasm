use core::fmt::Display;
use core::mem::DropGuard;
use core::time::Duration;
use std::collections::BTreeSet;
use std::io::{self, Write as _};

use rasm_boat::SandboxState;
use rasm_worktrees::Snapshot;
use tokio::sync::watch;
use tokio_util::task::AbortOnDropHandle;

use super::{CommandError, serve};
use crate::cli::Task;
use crate::errors::{AppError, Failure};
use crate::pool::{Pool, PoolError, Taken, Want, lease, supply};
use crate::runner::{Host, Spec};
use crate::signals::Interrupts;
use crate::state::{Lease, LeaseKind, Member, ProjectState, Service, Start};
use crate::{output, sync, system, transport};

// --- [VALUES] --------------------------------------------------------------------------

pub(super) const RECONNECT_FOR: Duration = Duration::from_mins(10);

// --- [TYPES] ---------------------------------------------------------------------------

pub(super) struct Connection<'context> {
    pub(super) pool: &'context Pool<'context>,
    lease: Lease,
    pub(super) taken: Taken,
    pub(super) stopped: watch::Receiver<Option<(String, SandboxState)>>,
    polling: AbortOnDropHandle<()>,
    pub(super) start: Option<Start>,
}

impl<'context> Connection<'context> {
    pub(super) fn open(pool: &'context Pool<'context>, want: Want<'_>, request: &Lease) -> Result<Self, AppError> {
        let opened = system::now_ms();
        let mut taken = Taken::acquire(pool, want, Some(request))?;
        let lease = taken.member.leases.extract_if(.., |held| held.pid == request.pid).next().ok_or(PoolError::NoLease)?;
        let start = taken.member.start.as_ref().filter(|start| start.connected_at() >= opened).cloned();
        let (sender, stopped) = watch::channel(None);
        let polling = serve::monitor(pool, taken.target.alias.as_str(), taken.member.role, sender);
        let held = DropGuard::new(Self { pool, lease, taken, stopped, polling, start }, |connection| connection.finish(|_| {}));
        let cancel = |nonce: &str| {
            let ran = sync::invoke(&held.host(None), &["cancel-run".to_owned(), format!("nonce={nonce}")], None, Duration::from_mins(1))?;
            transport::completed(&ran, "cancelling the run").map_err(AppError::from)
        };
        let cancelled: BTreeSet<_> = held
            .taken
            .member
            .orphaned_runs
            .iter()
            .map(String::as_str)
            .filter(|nonce| cancel(nonce).inspect_err(|error| output::note(format_args!("could not cancel the orphaned command: {error}"))).is_ok())
            .collect();
        let forget = |member: &mut Member| member.orphaned_runs.retain(|nonce| !cancelled.contains(nonce.as_str()));
        let removed = (!cancelled.is_empty()).then(|| pool.store.member(&held.taken.target.alias, forget)).transpose()?.flatten();
        removed.is_some().then(|| output::note(format_args!("cancelled a run on {} whose client was gone", held.taken.member.name)));
        Ok(DropGuard::dismiss(held))
    }

    pub(super) fn again(&mut self) -> Result<bool, AppError> {
        self.taken.renewed();
        let open = |want| Self::open(self.pool, want, &self.lease);
        let mut next = match open(Want::Named(&self.taken.target.alias)) {
            Err(error) if let Failure::Pool(PoolError::NoMember { .. } | PoolError::Ended(_)) = error.cause.as_ref() => open(self.pool.placement()),
            attempt => attempt,
        }?;
        let replaced = self.taken.target.alias != next.taken.target.alias;
        next.taken.acquired = self.taken.acquired;
        next.taken.warm = self.taken.warm;
        next.start = next.start.or(self.start.take());
        *self = next;
        Ok(replaced)
    }

    pub(super) fn host<'run>(&'run self, spec: Option<&'run Spec>) -> Host<'run> { self.pool.host(&self.taken.target, &self.taken.member, spec) }

    pub(super) const fn request<'run>(&'run self, snapshot: &'run Snapshot<'run>) -> sync::MirrorRequest<'run> {
        sync::MirrorRequest { project: &self.pool.project, snapshot, held: &self.taken.member.sync }
    }

    pub(super) fn change_lease(&self, change: impl FnOnce(&mut Lease)) -> Result<(), PoolError> { self.pool.store.try_update(|state| self.lease(state, None).map(change)) }

    pub(super) fn serve(&self, service: Service) -> Result<(), PoolError> {
        self.pool.store.try_update(|state| {
            let held = self.lease(state, Some(&service.ports))?;
            held.service = Some(service);
            Ok(())
        })
    }

    pub(super) fn set_started(&self, started: bool) -> Result<(), PoolError> {
        self.pool.store.try_update(|state| {
            let lease = self.lease(state, None)?;
            lease.service.as_mut().ok_or(PoolError::NoLease)?.started = started;
            lease.shared |= started;
            Ok(())
        })
    }

    pub(super) fn finish(mut self, change: impl FnOnce(&mut Member)) {
        drop(self.polling);
        self.taken.renewed();
        let pool = self.pool;
        let released = pool.store.try_update(|state| {
            let member = state.find_mut(&self.taken.target.alias).ok_or(PoolError::NoLease)?;
            let _released = member.leases.extract_if(.., |held| self.lease.same_holder(held)).next().ok_or(PoolError::NoLease)?;
            member.drop_dead_leases();
            change(member);
            let now = system::now_ms();
            member.last_used_at = now;
            let prune = (member.prunable() && state.can_prune(now)).then(|| Task::Prune { project: pool.project.name.clone() });
            Ok::<_, PoolError>(prune.or_else(|| supply::is_due(state, pool, now).then(|| supply::task(&pool.project))))
        });
        match released {
            Ok(Some(task)) => lease::detach(task),
            Ok(None) => {}
            Err(error) => output::note(format_args!("warning: could not release the lease: {error}")),
        }
    }

    fn lease<'state>(&self, state: &'state mut ProjectState, ports: Option<&[u16]>) -> Result<&'state mut Lease, PoolError> {
        let member = state.find_mut(&self.taken.target.alias).ok_or(PoolError::NoLease)?;
        ports.map(|ports| lease::check_ports(member, ports)).transpose()?;
        member.leases.iter_mut().find(|held| self.lease.same_holder(held)).ok_or(PoolError::NoLease)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn with_session<T>(
    pool: &Pool<'_>,
    selected: Option<&str>,
    label: impl Display,
    work: impl FnOnce(&Connection<'_>, &Interrupts) -> Result<T, AppError>,
) -> Result<(Option<u8>, Result<T, AppError>), AppError> {
    let want = selected.map_or(Want::Own, Want::Named);
    let label = label.to_string();
    let connection = Connection::open(pool, want, &Lease { shared: true, ..Lease::new(LeaseKind::Session, &label) })?;
    let outcome = crate::signals::install().map(|interrupts| {
        let config = &pool.project.config;
        let spec = (!config.setup.is_empty()).then(|| Spec::new(config, [])).flatten();
        let finished = spec.as_ref().map(|spec| set_up(&connection, &label, spec)).transpose().and_then(|_| work(&connection, &interrupts));
        (interrupts, finished)
    });
    connection.finish(|_| {});
    outcome.map(|(interrupts, finished)| (interrupts.exit_status(), finished)).map_err(Into::into)
}

fn set_up(connection: &Connection<'_>, label: &str, spec: &Spec) -> Result<(), AppError> {
    let args = ["setup".to_owned(), format!("spec={}", spec.hash)];
    let ran = sync::invoke(&connection.host(Some(spec)), &args, None, Duration::MAX)?;
    io::stderr().lock().write_all(&ran.stderr).map_err(transport::TransferError::io("writing setup output"))?;
    Ok(ran.status.success().ok_or_else(|| CommandError::SetupFailed { member: connection.taken.member.name.clone(), status: ran.status, label: label.to_owned() })?)
}
