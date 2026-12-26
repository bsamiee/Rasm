use core::fmt::Display;
use core::time::Duration;
use std::io::{self, Write as _};

use super::{CommandError, runner_host};
use crate::errors::{AppError, Failure};
use crate::pool::{Pool, PoolError, Taken, Want, lease};
use crate::runner::Spec;
use crate::signals::Interrupts;
use crate::state::{Lease, LeaseKind, Member, Start};
use crate::{output, sync, system};

// --- [TYPES] ---------------------------------------------------------------------------

pub(super) struct Connection<'context> {
    pub(super) pool: &'context Pool<'context>,
    want: Want,
    lease: Lease,
    pub(super) taken: Taken,
    pub(super) start: Option<Start>,
}

impl<'context> Connection<'context> {
    pub(super) fn open(pool: &'context Pool<'context>, want: Want, lease: Lease) -> Result<Self, AppError> {
        let opened = system::now_ms();
        let taken = pool.acquire(&want, Some(&lease))?;
        let start = taken.member.start.as_ref().filter(|start| start.at + start.starting_ms + start.connecting_ms >= opened).cloned();
        let orphans = lease::cancel_orphaned_runs(&pool.store, &taken.member.create_key, &runner_host(&taken.target, &taken.member, None, None), &pool.project.name);
        let held = Self { pool, want, lease, taken, start };
        match orphans {
            Ok(count) => {
                (count > 0).then(|| output::note(format_args!("cancelled a run on {} whose client was gone", held.taken.member.name)));
                Ok(held)
            }
            Err(error) => {
                held.finish(|_| {});
                Err(error)
            }
        }
    }

    pub(super) fn again(&mut self) -> Result<(), AppError> {
        let open = |want| Self::open(self.pool, want, self.lease.clone());
        let next = open(Want::Named(self.taken.member.name.clone())).or_else(|error| match error.cause.as_ref() {
            Failure::Pool(PoolError::NoMember { .. } | PoolError::Ended(_)) => open(self.want.clone()),
            _ => Err(error),
        })?;
        self.taken =
            Taken { acquired: self.taken.acquired, warm: self.taken.warm, waited: self.taken.waited + next.taken.waited, connected: self.taken.connected + next.taken.connected, ..next.taken };
        self.start = next.start.or(self.start.take());
        Ok(())
    }

    pub(super) fn id(&self) -> &str { self.taken.member.id.as_deref().unwrap_or_default() }

    pub(super) fn finish(self, change: impl FnOnce(&mut Member)) {
        let changed = |member: &mut Member| {
            change(member);
            member.last_used_at = system::now_ms();
        };
        let (project, environment) = (&self.pool.project.name, self.pool.project.config.sandbox.environment.as_deref());
        lease::finish(&self.pool.store, project, environment, &self.taken.member.create_key, &self.pool.project.settings, changed)
            .unwrap_or_else(|error| output::note(format_args!("warning: could not release the lease: {error}")));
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
    let outcome = Interrupts::install().map(|interrupts| {
        let finished = (!pool.project.config.setup.is_empty()).then(|| set_up(&connection, &label)).transpose().and_then(|_| work(&connection, &interrupts));
        (interrupts, finished)
    });
    connection.finish(|_| {});
    outcome.map(|(interrupts, finished)| (interrupts.exit_status(), finished)).map_err(Into::into)
}

fn set_up(Connection { pool, taken, .. }: &Connection<'_>, label: &str) -> Result<(), AppError> {
    let spec = Spec::new(&pool.project);
    let args = ["setup".to_owned(), pool.project.name.clone(), format!("spec={}", spec.hash)];
    let (ran, _) = sync::invoke(&runner_host(&taken.target, &taken.member, Some(spec), None), &args, &[], Duration::MAX)?;
    drop(io::stderr().lock().write_all(&ran.stderr));
    Ok(ran.status.success().ok_or_else(|| CommandError::SetupFailed { member: taken.member.name.clone(), status: ran.status, label: label.to_owned() })?)
}
