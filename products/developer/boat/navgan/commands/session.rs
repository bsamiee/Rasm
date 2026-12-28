use core::fmt::Display;
use core::mem::DropGuard;
use core::time::Duration;
use std::io::{self, Write as _};

use rasm_boat::SandboxState;
use rasm_worktrees::Snapshot;
use tokio::sync::watch;
use tokio_util::task::AbortOnDropHandle;

use super::{CommandError, serve};
use crate::errors::{AppError, Failure};
use crate::pool::{Pool, PoolError, Taken, Want, lease};
use crate::runner::Spec;
use crate::signals::Interrupts;
use crate::state::{Lease, LeaseKind, Member, Start};
use crate::{output, sync, system};

// --- [VALUES] --------------------------------------------------------------------------

pub(super) const RECONNECT_FOR: Duration = Duration::from_mins(10);

// --- [TYPES] ---------------------------------------------------------------------------

pub(super) struct Connection<'context> {
    pub(super) pool: &'context Pool<'context>,
    want: Want,
    lease: Lease,
    pub(super) taken: Taken,
    pub(super) stopped: watch::Receiver<Option<(String, SandboxState)>>,
    polling: AbortOnDropHandle<()>,
    pub(super) start: Option<Start>,
}

impl<'context> Connection<'context> {
    pub(super) fn open(pool: &'context Pool<'context>, want: Want, lease: Lease) -> Result<Self, AppError> {
        let opened = system::now_ms();
        let taken = pool.acquire(&want, Some(&lease))?;
        let start = taken.member.start.as_ref().filter(|start| start.at + start.starting_ms + start.connecting_ms >= opened).cloned();
        let (sender, stopped) = watch::channel(None);
        let polling = serve::monitor(pool, taken.target.alias(), taken.member.role, sender);
        let held = DropGuard::new(Self { pool, want, lease, taken, stopped, polling, start }, |connection| connection.finish(|_| {}));
        let Taken { member, target, .. } = &held.taken;
        let orphans = lease::cancel_orphaned_runs(&pool.store, member, &pool.host(target, member, None))?;
        (orphans > 0).then(|| output::note(format_args!("cancelled a run on {} whose client was gone", member.name)));
        Ok(DropGuard::dismiss(held))
    }

    pub(super) fn again(&mut self) -> Result<(), AppError> {
        self.taken.renewed();
        let open = |want| Self::open(self.pool, want, self.lease.clone());
        let next = match open(Want::Named(self.taken.target.alias().to_owned())) {
            Err(error) if let Failure::Pool(PoolError::NoMember { .. } | PoolError::Ended(_)) = error.cause.as_ref() => open(self.want.clone()),
            attempt => attempt,
        }?;
        self.taken =
            Taken { acquired: self.taken.acquired, warm: self.taken.warm, waited: self.taken.waited + next.taken.waited, connected: self.taken.connected + next.taken.connected, ..next.taken };
        self.start = next.start.or(self.start.take());
        self.stopped = next.stopped;
        self.polling = next.polling;
        Ok(())
    }

    pub(super) const fn request<'run>(&'run self, snapshot: &'run Snapshot<'run>) -> sync::MirrorRequest<'run> {
        sync::MirrorRequest { project: &self.pool.project, snapshot, held: &self.taken.member.sync }
    }

    pub(super) fn finish(mut self, change: impl FnOnce(&mut Member)) {
        drop(self.polling);
        self.taken.renewed();
        let changed = |member: &mut Member| {
            change(member);
            member.last_used_at = system::now_ms();
        };
        lease::finish(self.pool, self.taken.target.alias(), changed).unwrap_or_else(|error| output::note(format_args!("warning: could not release the lease: {error}")));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn with_session<T>(
    pool: &Pool<'_>,
    selected: Option<&str>,
    label: impl Display,
    work: impl FnOnce(&Connection<'_>, &Interrupts) -> Result<T, AppError>,
) -> Result<(Option<u8>, Result<T, AppError>), AppError> {
    let want = selected.map_or(Want::Own, |name| Want::Named(name.to_owned()));
    let label = label.to_string();
    let connection = Connection::open(pool, want, Lease::new(LeaseKind::Session, &label).beside_others())?;
    let outcome = crate::signals::install().map(|interrupts| {
        let config = &pool.project.config;
        let spec = (!config.setup.is_empty()).then(|| Spec::new(config)).flatten();
        let finished = spec.as_ref().map(|spec| set_up(&connection, &label, spec)).transpose().and_then(|_| work(&connection, &interrupts));
        (interrupts, finished)
    });
    connection.finish(|_| {});
    outcome.map(|(interrupts, finished)| (interrupts.exit_status(), finished)).map_err(Into::into)
}

fn set_up(Connection { pool, taken, .. }: &Connection<'_>, label: &str, spec: &Spec) -> Result<(), AppError> {
    let args = ["setup".to_owned(), format!("spec={}", spec.hash)];
    let ran = sync::invoke(&pool.host(&taken.target, &taken.member, Some(spec)), &args, None, Duration::MAX)?;
    io::stderr().lock().write_all(&ran.stderr).map_err(crate::transport::TransferError::io("writing setup output"))?;
    Ok(ran.status.success().ok_or_else(|| CommandError::SetupFailed { member: taken.member.name.clone(), status: ran.status, label: label.to_owned() })?)
}
