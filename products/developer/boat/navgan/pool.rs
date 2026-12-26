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
use std::time::Instant;

use rasm_boat::{Deletion, DeletionStatus, ErrorKind, Provider, ProviderError, SandboxState};
use rasm_ssh::Target;

use crate::errors::AppError;
use crate::paths::Paths;
use crate::project::{Definition, Workspace};
use crate::runs::{self, Removal, Removed};
use crate::state::{Lease, Member, Role, StateError, Step, Store};
use crate::{Context, output, provider, system, telemetry, transport};

// --- [VALUES] --------------------------------------------------------------------------

pub(crate) const LABEL_PROJECT: &str = "boatparty.project";
pub(crate) const LABEL_ROLE: &str = "boatparty.use";
pub(crate) const START_LIMIT: Duration = Duration::from_mins(5);
const DELETION_LIMIT: Duration = Duration::from_mins(5);

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub(crate) struct Taken {
    pub(crate) member: Member,
    pub(crate) target: Target,
    pub(crate) acquired: &'static str,
    pub(crate) warm: bool,
    pub(crate) waited: Duration,
    pub(crate) connected: Duration,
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
        acquire::Acquisition { pool: self, want, lease, began: Instant::now(), workspace: self.workspace.key() }.run()
    }

    pub(crate) fn builder(&self, lease: &Lease) -> Result<Provisioned, PoolError> {
        let left = self.store.try_update(|pool| match pool.builder().cloned() {
            Some(builder) if builder.busy() => Err(PoolError::BaseBusy { name: builder.name.clone(), holders: builder.holders() }),
            held => Ok(held),
        })?;
        left.map_or(Ok(()), |builder| self.discard(&builder, Removal::Builder))?;
        let member = self.store.update(|pool| {
            let now = system::now_ms();
            let key = pool.add(format!("bp-{}-builder", self.project.name), Role::Builder, now);
            pool.find_mut(&key).map(|builder| {
                builder.hold(lease, None, now);
                builder.clone()
            })
        })?;
        let member = member.ok_or(PoolError::NoLease)?;
        provision::provision(self, &member).inspect_err(|_| drop(self.discard(&member, Removal::StartFailed)))
    }

    pub(crate) fn discard(&self, member: &Member, reason: Removal) -> Result<(), PoolError> {
        let id = member.id.clone().or_else(|| self.store.load().ok()?.find(&member.create_key)?.id.clone());
        id.as_deref().map(|id| self.delete(&member.name, id)).transpose()?;
        self.forget(member)?;
        id.map_or(Ok(()), |id| self.removed(&Member { id: Some(id), ..member.clone() }, reason))
    }

    fn removed(&self, member: &Member, reason: Removal) -> Result<(), PoolError> {
        let removed = Removed::of(&self.project.name, member, reason, system::now_ms());
        runs::append(self.paths, &removed)?;
        telemetry::emit_removal(&removed);
        Ok(())
    }

    fn at(&self, member: &Member, step: Step) -> Result<Member, StateError> {
        self.modify(member, |held| held.bringing_up.iter_mut().for_each(|claim| (claim.step, claim.since) = (step, system::now_ms())))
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

    fn modify(&self, member: &Member, change: impl FnOnce(&mut Member)) -> Result<Member, StateError> {
        self.store.update(|pool| {
            let index = pool.members.iter().position(|held| held.create_key == member.create_key);
            let held = match index {
                Some(index) => &mut pool.members[index],
                None => pool.members.push_mut(member.clone()),
            };
            change(held);
            held.clone()
        })
    }

    fn forget(&self, member: &Member) -> Result<(), PoolError> { self.store.update(|pool| drop(pool.remove(&member.create_key))).map_err(PoolError::from) }

    pub(crate) fn release(&self) -> Result<(), PoolError> { self.store.update(|pool| pool.drop_leases_of(std::process::id())).map_err(PoolError::from) }

    pub(crate) fn delete(&self, name: &str, id: &str) -> Result<Option<Deletion>, PoolError> {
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
    }

    fn await_deletion(&self, name: &str, id: &str, deletion: Deletion) -> Result<Deletion, PoolError> {
        let end = Instant::now() + DELETION_LIMIT;
        wait::settle(deletion, &mut |deletion| {
            let deletion = match deletion.status {
                DeletionStatus::Completed => Ok(deletion),
                DeletionStatus::Pending | DeletionStatus::Processing | DeletionStatus::Blocked => wait::retry(|| self.provider.deletion(&deletion.operation_id)),
            }?;
            match deletion.status {
                DeletionStatus::Completed if wait::retry(|| self.provider.get(id))?.state == SandboxState::Gone => Ok(Break(deletion)),
                DeletionStatus::Completed => self.ask_deletion(id)?.map_or_else(|| Ok(Break(deletion)), |again| wait_for_deletion(name, id, end, again)),
                DeletionStatus::Pending | DeletionStatus::Processing | DeletionStatus::Blocked => wait_for_deletion(name, id, end, deletion),
            }
        })
    }

    fn ask_deletion(&self, id: &str) -> Result<Option<Deletion>, ProviderError> {
        let target = transport::sandbox(self.paths, id);
        target.close_master();
        let deletion = match wait::retry(|| self.provider.delete(id)) {
            Err(error) if matches!(error.kind(), ErrorKind::NotFound) => None,
            deletion => Some(deletion?),
        };
        target.remove_files();
        Ok(deletion)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn wait_for_deletion(name: &str, id: &str, end: Instant, deletion: Deletion) -> Result<core::ops::ControlFlow<Deletion, Deletion>, PoolError> {
    (Instant::now() < end).ok_or_else(|| PoolError::DeletionTimeout { name: name.to_owned(), id: id.to_owned(), waited: wait::seconds(DELETION_LIMIT) })?;
    thread::sleep(wait::poll_interval());
    Ok(Continue(deletion))
}

fn millis(duration: Duration) -> u64 { u64::try_from(duration.as_millis()).unwrap_or(u64::MAX) }

pub(crate) use acquire::{OVERLOADED_PERCENT, Want, check_idle, release_workspace};
pub(crate) use errors::PoolError;
pub(crate) use provision::{BUILDER_ENVIRONMENT, Provisioned, connect};
