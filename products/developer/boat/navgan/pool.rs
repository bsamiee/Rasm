// --- [MODULES] -------------------------------------------------------------------------

mod acquire;
mod errors;
pub(crate) mod lease;
mod provision;
pub(crate) mod starts;
pub(crate) mod supply;
pub(crate) mod wait;

use core::ops::ControlFlow::{Break, Continue};
use core::time::Duration;
use std::thread;

use rasm_boat::{Deletion, DeletionStatus, ErrorKind, Provider, ProviderError, Sandbox, SandboxState};
use rasm_ssh::Target;
use tokio::runtime::Handle;
use tokio::task::JoinSet;
use tokio::time::Instant;

use crate::errors::AppError;
use crate::paths::Paths;
use crate::project::{Definition, Workspace};
use crate::runs::{self, Removal, Removed};
use crate::state::{BringingUp, Lease, Member, Role, StateError, Step, Store};
use crate::{Context, output, provider, system, telemetry, transport};

// --- [VALUES] --------------------------------------------------------------------------

pub(crate) const LABEL_PROJECT: &str = "boatparty.project";
pub(crate) const LABEL_ROLE: &str = "boatparty.use";
const START_LIMIT: Duration = Duration::from_mins(5);
const DELETION_LIMIT: Duration = Duration::from_mins(5);

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug)]
pub(crate) struct Taken {
    pub(crate) member: Member,
    pub(crate) target: Target,
    pub(crate) acquired: &'static str,
    pub(crate) warm: bool,
    pub(crate) waited: Duration,
    pub(crate) connected: Duration,
    pub(crate) renewal: JoinSet<()>,
}

impl Taken {
    pub(crate) fn renewed(&mut self) { Handle::current().block_on(core::mem::take(&mut self.renewal).join_all()); }
}

pub(crate) struct Pool<'host> {
    pub(crate) paths: &'host Paths,
    pub(crate) store: Store,
    pub(crate) provider: Provider,
    pub(crate) project: Definition,
    pub(crate) workspace: Workspace,
}

impl<'host> Pool<'host> {
    pub(crate) fn open(ctx: &'host Context) -> Result<Self, AppError> {
        let workspace = Workspace::current()?;
        let project = workspace.load_project(&ctx.paths)?;
        Self::of(ctx, workspace, project)
    }

    pub(crate) fn of(ctx: &'host Context, workspace: Workspace, project: Definition) -> Result<Self, AppError> {
        let store = Store::new(&ctx.paths, &project.name);
        Ok(Self { paths: &ctx.paths, store, provider: provider::connect()?, project, workspace })
    }

    pub(crate) fn acquire(&self, want: &Want, lease: Option<&Lease>) -> Result<Taken, PoolError> {
        acquire::Acquisition { pool: self, want, lease, workspace: self.workspace.key(), began: Instant::now() }.run()
    }

    pub(crate) fn builder(&self, lease: &Lease) -> Result<Provisioned, PoolError> {
        let state = self.store.load()?;
        match state.builder() {
            Some(builder) if builder.busy() => Err(PoolError::BaseBusy { name: builder.name.clone(), holders: builder.holders() }),
            Some(builder) => self.discard(builder, Removal::Builder).map(drop),
            None => Ok(()),
        }?;
        let member = self.store.update(|pool| {
            let now = system::now_ms();
            let builder = pool.add(format!("bp-{}-builder", self.project.name), Role::Builder, now);
            builder.hold(lease, None, now);
            builder.clone()
        })?;
        provision::provision(self, &member)
            .and_then(|up| up.ok_or(PoolError::NoLease))
            .inspect_err(|_| self.discard(&member, Removal::StartFailed).map_or_else(|error| output::note(format_args!("could not discard failed builder: {error}")), drop))
    }

    pub(crate) fn discard(&self, member: &Member, reason: Removal) -> Result<Option<Deletion>, PoolError> {
        let selected = self.store.try_update(|state| {
            let held = state.claim_mut(&member.create_key).ok_or(PoolError::NoLease)?;
            match reason {
                Removal::Rm => check_idle(held, "delete")?,
                Removal::Builder | Removal::StartFailed | Removal::Unneeded | Removal::Stopped | Removal::Broken | Removal::Unrecorded => {
                    let pid = std::process::id();
                    (held.live_leases().all(|lease| lease.pid == pid) && held.claimed().is_none_or(|claim| claim.pid == pid)).ok_or(PoolError::NoLease)?;
                }
            }
            held.bringing_up = Some(BringingUp::new(Step::Deleting, system::now_ms()));
            Ok::<_, PoolError>(held.clone())
        })?;
        let name = &selected.name;
        let delete = |id: &str| {
            self.ask_deletion(id)?.map_or_else(
                || {
                    output::note(format_args!("{name} ({id}) was already gone at the provider"));
                    Ok(None)
                },
                |deletion| {
                    output::note(format_args!("deleting {name} ({id})"));
                    self.await_deletion(name, id, deletion).map(Some)
                },
            )
        };
        let deletion = selected.id.as_deref().map(delete).transpose()?.flatten();
        self.removed(&selected, reason)?;
        Ok(deletion)
    }

    fn removed(&self, member: &Member, reason: Removal) -> Result<(), PoolError> {
        let at = system::now_ms();
        let latest = self.store.try_update(|state| {
            let held = state.remove(member).filter(|current| current.id.is_some());
            held.as_ref().map(|current| runs::append(self.paths, &Removed::of(&self.project.name, current, reason, at))).transpose()?;
            Ok::<_, PoolError>(held)
        })?;
        latest.as_ref().into_iter().for_each(|held| telemetry::emit_removal(&Removed::of(&self.project.name, held, reason, at)));
        Ok(())
    }

    fn at(&self, member: &Member, step: Step) -> Result<(), StateError> {
        self.store.update(|state| state.claim_mut(&member.create_key).and_then(|held| held.bringing_up.as_mut()).into_iter().for_each(|claim| (claim.step, claim.since) = (step, system::now_ms())))
    }

    pub(crate) fn resolve(&self, key: Option<&str>) -> Result<Member, PoolError> {
        let workspace = self.workspace.key();
        let pool = self.store.load()?;
        let found = key.map_or_else(|| pool.working_member(&workspace, None), |key| pool.find(key));
        found.cloned().ok_or_else(|| match key {
            Some(key) => PoolError::NoMember { project: self.project.name.clone(), key: key.to_owned() },
            None => PoolError::NoWorkspaceMember { project: self.project.name.clone(), workspace },
        })
    }

    pub(crate) fn release(&self) -> Result<(), PoolError> { self.store.update(|pool| pool.drop_leases_of(std::process::id())).map_err(PoolError::from) }

    fn await_deletion(&self, name: &str, id: &str, deletion: Deletion) -> Result<Deletion, PoolError> {
        let end = Instant::now() + DELETION_LIMIT;
        wait::settle(deletion, &mut |pending| {
            let current = match pending.status {
                DeletionStatus::Completed => Ok(pending),
                DeletionStatus::Pending | DeletionStatus::Processing | DeletionStatus::Blocked => wait::retry(|| self.provider.deletion(&pending.operation_id)),
            }?;
            match current.status {
                DeletionStatus::Completed if wait::retry(|| self.provider.get(id))?.state == SandboxState::Gone => Ok(Break(current)),
                DeletionStatus::Completed => self.ask_deletion(id)?.map_or_else(|| Ok(Break(current)), |again| wait_for_deletion(name, id, end, again)),
                DeletionStatus::Pending | DeletionStatus::Processing | DeletionStatus::Blocked => wait_for_deletion(name, id, end, current),
            }
        })
    }

    fn ask_deletion(&self, id: &str) -> Result<Option<Deletion>, ProviderError> {
        let target = transport::sandbox(self.paths, id);
        _ = target.close_master();
        let deletion = match wait::retry(|| self.provider.delete(id)) {
            Err(error) if *error.kind() == ErrorKind::NotFound => None,
            deletion => Some(deletion?),
        };
        _ = target.remove_files();
        Ok(deletion)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn stale_start(sandbox: &Sandbox, now: u64) -> bool { sandbox.created_at.is_some_and(|at| now.saturating_sub(system::milliseconds(at)) >= millis(START_LIMIT)) }

fn wait_for_deletion(name: &str, id: &str, end: Instant, deletion: Deletion) -> Result<core::ops::ControlFlow<Deletion, Deletion>, PoolError> {
    (Instant::now() < end).ok_or_else(|| PoolError::DeletionTimeout { name: name.to_owned(), id: id.to_owned(), waited: wait::seconds(DELETION_LIMIT) })?;
    thread::sleep(wait::poll_interval());
    Ok(Continue(deletion))
}

fn millis(duration: Duration) -> u64 { u64::try_from(duration.as_millis()).unwrap_or(u64::MAX) }

pub(crate) use acquire::{OVERLOADED_PERCENT, Want, check_idle, release_workspace};
pub(crate) use errors::PoolError;
pub(crate) use provision::{BUILDER_ENVIRONMENT, Provisioned, connect};
