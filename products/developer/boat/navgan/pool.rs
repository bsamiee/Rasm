// --- [MODULES] -------------------------------------------------------------------------

mod acquire;
mod errors;
pub(crate) mod lease;
mod provision;
pub(crate) mod starts;
pub(crate) mod supply;
pub(crate) mod wait;

use core::num::NonZero;
use core::time::Duration;

use rasm_boat::lifecycle::{Deletion, DeletionStatus};
use rasm_boat::{Client, ErrorKind, Sandbox};
use rasm_ssh::Target;
use tokio::runtime::Handle;
use tokio::task::JoinSet;
use tokio::time::Instant;

use crate::config::NAME_PREFIX;
use crate::errors::AppError;
use crate::paths::Paths;
use crate::project::{Definition, Workspace};
use crate::runs::{self, Removal, Removed};
use crate::state::{BringingUp, Lease, Member, PendingDeletion, Requirements, Role, StateError, Step, Store};
use crate::{Context, output, provider, system, telemetry, transport};

// --- [VALUES] --------------------------------------------------------------------------

pub(crate) const LABEL_PROJECT: &str = "navgan.project";
pub(crate) const LABEL_ROLE: &str = "navgan.use";
pub(crate) const LABEL_SNAPSHOT: &str = "navgan.snapshot";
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
    pub(crate) provider: Client,
    pub(crate) project: Definition,
    pub(crate) requirements: Requirements,
    pub(crate) workspace: Workspace,
}

impl<'host> Pool<'host> {
    pub(crate) fn open(ctx: &'host Context) -> Result<Self, AppError> {
        let (workspace, project) = Workspace::open(&ctx.paths, None)?;
        Self::of(ctx, workspace, project)
    }

    pub(crate) fn of(ctx: &'host Context, workspace: Workspace, project: Definition) -> Result<Self, AppError> {
        let store = Store::new(&ctx.paths, &project.name);
        let requirements = Requirements::from(&project);
        Ok(Self { paths: &ctx.paths, store, provider: provider::connect()?, project, requirements, workspace })
    }

    pub(crate) fn acquire(&self, want: &Want, lease: Option<&Lease>) -> Result<Taken, PoolError> {
        acquire::Acquisition { pool: self, want, lease, workspace: self.workspace.key(), began: Instant::now() }.run()
    }

    pub(crate) fn builder(&self, lease: &Lease) -> Result<Provisioned, PoolError> {
        let occupied = |builder: &Member| PoolError::BaseBusy { name: builder.name.clone(), holders: builder.holders() };
        self.store
            .load()?
            .builder()
            .map(|builder| {
                (!builder.busy()).ok_or_else(|| occupied(builder))?;
                self.discard(builder, Removal::Builder)
            })
            .transpose()?;
        let member = self.store.try_update(|pool| {
            pool.builder().map_or(Ok(()), |builder| Err(occupied(builder)))?;
            let now = system::now_ms();
            let builder = pool.add(format!("{NAME_PREFIX}{}-builder", self.project.name), Role::Builder, now);
            builder.hold(lease, None, now);
            Ok::<_, PoolError>(builder.clone())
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
                    (held.live_leases().all(|lease| lease.pid == pid) && held.claimed().is_none_or(|claim| claim.pid == NonZero::new(pid))).ok_or(PoolError::NoLease)?;
                }
            }
            held.begin_deletion(system::now_ms());
            Ok::<_, PoolError>(held.clone())
        })?;
        let name = &selected.name;
        let reason = selected.deletion().map_or(reason, |pending| pending.reason);
        let keep_receipt = |operation: &Deletion| {
            let pending = PendingDeletion { operation: operation.operation_id.clone(), reason };
            self.change_deletion(&selected, |claim| claim.deletion = Some(pending))?.ok_or(PoolError::NoLease)
        };
        let delete = |id: &str| {
            let target = transport::sandbox(self.paths, id);
            let policy = wait::policy(DELETION_LIMIT);
            let timeout = || PoolError::DeletionTimeout { name: name.clone(), id: id.to_owned(), waited: wait::seconds(DELETION_LIMIT) };
            let request = || {
                _ = target.close_master();
                let accepted = policy.retry_if(|| self.provider.delete(id), |error| *error.kind() == ErrorKind::RequestRateLimited)?;
                accepted.as_ref().filter(|operation| operation.status != DeletionStatus::Completed).map(keep_receipt).transpose()?;
                Ok::<_, PoolError>(accepted)
            };
            let accepted = selected.deletion().map_or_else(request, |pending| policy.retry(|| self.provider.deletion(&pending.operation)).map(Some).map_err(PoolError::from))?;
            _ = target.remove_files();
            match accepted {
                None => {
                    output::note(format_args!("{name} ({id}) was already gone at the provider"));
                    Ok(None)
                }
                Some(deletion) => {
                    output::note(format_args!("deleting {name} ({id})"));
                    deletion.wait(&self.provider, policy)?.map(Some).ok_or_else(timeout)
                }
            }
        };
        selected.id.as_deref().map(delete).transpose().map(Option::flatten).and_then(|deletion| self.removed(&selected, reason).map(|()| deletion)).inspect_err(|_| {
            self.change_deletion(&selected, |claim| claim.pid = None).map_or_else(|error| output::note(format_args!("could not release the deletion claim for {name}: {error}")), drop);
        })
    }

    fn change_deletion<T>(&self, member: &Member, change: impl FnOnce(&mut BringingUp) -> T) -> Result<Option<T>, StateError> {
        self.store.update(|state| {
            let original = member.bringing_up.as_ref()?;
            let current = state.claim_mut(&member.create_key)?.bringing_up.as_mut()?;
            (current.step == Step::Deleting && current.started_at == original.started_at && current.pid == original.pid).then(|| change(current))
        })
    }

    fn removed(&self, member: &Member, reason: Removal) -> Result<(), PoolError> {
        let at = system::now_ms();
        let removed = self.store.try_update(|state| {
            let record = state.remove(member).filter(|current| current.id.is_some()).map(|current| Removed::of(&self.project.name, current, reason, at));
            record.iter().try_for_each(|record| runs::append(self.paths, record))?;
            Ok::<_, PoolError>(record)
        })?;
        removed.iter().for_each(telemetry::emit_removal);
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
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn stale_start(sandbox: &Sandbox, now: u64) -> bool { sandbox.created_at.is_some_and(|at| now.saturating_sub(system::milliseconds(at)) >= millis(START_LIMIT)) }

fn millis(duration: Duration) -> u64 { u64::try_from(duration.as_millis()).unwrap_or(u64::MAX) }

pub(crate) use acquire::{OVERLOADED_PERCENT, Want, check_idle, release_workspace};
pub(crate) use errors::PoolError;
pub(crate) use provision::{Provisioned, connect};
