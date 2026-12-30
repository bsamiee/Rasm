use core::cell::{Cell, OnceCell};
use core::cmp::Reverse;
use core::mem::DropGuard;
use core::ops::ControlFlow::{Break, Continue};
use core::time::Duration;
use std::collections::BTreeSet;
use std::panic::resume_unwind;
use std::thread;

use itertools::Itertools as _;
use rasm_boat::ErrorKind;
use rasm_ssh::Target;
use tokio::runtime::Handle;
use tokio::task::JoinSet;
use tokio::time::Instant;

use super::{Pool, PoolError, lease, millis, supply, wait};
use crate::state::{Lease, LeaseKind, Member, ProjectState, Request, Role, StateError};
use crate::transport::TransferError;
use crate::{output, system, transport};

// --- [VALUES] --------------------------------------------------------------------------

pub(crate) const OVERLOADED_PERCENT: u8 = 15;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, strum::EnumIs)]
pub(crate) enum Want<'member> {
    Own,
    Spare,
    Named(&'member str),
}

#[derive(strum::IntoStaticStr)]
#[strum(serialize_all = "lowercase")]
enum How {
    Own,
    Spare,
    Borrowed,
}

enum Choice<'pool> {
    Take(&'pool Member, How),
    Wait(Option<&'pool Member>),
}

struct Acquisition<'request, 'host> {
    pool: &'request Pool<'host>,
    want: Want<'request>,
    lease: Option<&'request Lease>,
    workspace: String,
    began: Instant,
}

impl Acquisition<'_, '_> {
    fn choose<'pool>(&self, state: &'pool ProjectState, steps: &OnceCell<BTreeSet<String>>, now: u64) -> Result<Choice<'pool>, PoolError> {
        let project = &self.pool.project;
        let workspace = self.workspace.as_str();
        let held = match self.want {
            Want::Own => state.working_member(workspace),
            Want::Named(key) => Some(state.pool().find(|member| member.is(key)).ok_or_else(|| PoolError::NoMember { project: project.name.clone(), key: key.to_owned() })?),
            Want::Spare => None,
        };
        let serves = |member: &Member| member.serves(&self.pool.requirements);
        let shared = self.lease.is_none_or(|lease| lease.shared);
        let attached = |member: &Member| {
            self.want.is_named()
                || serves(member)
                || member.out_of_memory
                    && project.config.sandbox.oom_machine == Some(project.settings.machine)
                    && self.lease.is_some_and(|lease| lease.shared)
                    && member.environment.as_ref().is_none_or(|actual| actual.matches(project.config.sandbox.environment.as_deref(), None))
        };
        match held {
            Some(member) if member.is_usable(now) && !member.is_occupied(workspace, shared) && attached(member) => Ok(Choice::Take(member, How::Own)),
            Some(member) if self.want.is_named() => Ok(Choice::Wait(Some(member).filter(|item| item.is_usable(now)))),
            Some(member) if self.lease.is_none() && member.busy() => Ok(Choice::Wait(held)),
            _ => {
                let borrowing = state.has_no_start(now) && self.lease.is_some_and(|lease| [LeaseKind::Run, LeaseKind::Serve].contains(&lease.kind));
                let eligible = state.pool().filter(|member| member.is_idle(now) && serves(member)).map(|member| (member, member.is_unowned())).filter(|&(_, spare)| borrowing || spare).collect_vec();
                let checkout = &self.pool.workspace;
                let load_steps = || project.step_digests(checkout, checkout.head()?);
                let steps = (project.config.has_preparation() && eligible.iter().any(|(member, _)| member.steps.is_some())).then(|| steps.get_or_try_init(load_steps)).transpose()?;
                let rank = |&(member, spare): &(&Member, bool)| {
                    let fast = spare && project.settings.is_slow(member.thread_mib_per_second) != Some(true) && !member.is_overloaded();
                    let matching_steps = member.steps.as_ref().zip(steps).map_or(0, |(done, wanted)| done.intersection(wanted).count());
                    let last = member.last_workspace.as_deref() == Some(workspace);
                    let recent = (spare && last).then_some(member.last_used_at);
                    (spare, fast, last, matching_steps, member.last_workspace.is_none(), recent, Reverse(member.last_used_at))
                };
                Ok(match eligible.into_iter().max_by_key(rank) {
                    Some((member, true)) => Choice::Take(member, How::Spare),
                    Some((member, false)) => Choice::Take(member, How::Borrowed),
                    None => Choice::Wait(held.filter(|member| member.is_occupied(workspace, shared))),
                })
            }
        }
    }

    fn take(&self, state: &mut ProjectState, steps: &OnceCell<BTreeSet<String>>, now: u64) -> Result<Option<(Member, How)>, PoolError> {
        let workspace = self.workspace.as_str();
        match self.choose(state, steps, now)? {
            Choice::Take(chosen, how) => {
                self.want.is_named().then(|| check_owner(chosen, workspace)).transpose()?;
                let id = chosen.id.clone().ok_or(PoolError::NoLease)?;
                let owns = self.want.is_own() && !matches!(how, How::Borrowed) && state.working_member(workspace).is_none_or(|own| own.id.as_ref() == Some(&id) || !own.busy());
                state.drop_own_leases();
                state.members.iter_mut().filter(|member| owns && member.affinity.as_deref() == Some(workspace) && member.id.as_ref() != Some(&id)).for_each(|member| member.affinity = None);
                let member = state.find_mut(&id).ok_or(PoolError::NoLease)?;
                member.out_of_memory &= !owns || member.affinity.as_deref() == Some(workspace);
                (owns || matches!(how, How::Spare)).then(|| member.affinity = owns.then(|| workspace.to_owned()));
                self.lease.into_iter().for_each(|lease| member.hold(lease, Some(workspace), now));
                member.last_used_at = now;
                let taken = member.clone();
                state.requests.remove(&std::process::id());
                Ok(Some((taken, how)))
            }
            Choice::Wait(_) => Ok(None),
        }
    }

    fn ready(&self) -> Result<(Member, How), PoolError> {
        let since = system::now_ms();
        let pool = self.pool;
        let steps = OnceCell::new();
        let registered = DropGuard::new(Cell::new(false), |registered| {
            registered.get().then(|| self.waits(false).unwrap_or_else(|error| output::note(format_args!("cannot withdraw sandbox request: {error}"))));
        });
        wait::settle(None::<Instant>, &mut |noticed| {
            let state = pool.store.load()?;
            match (self.want, self.choose(&state, &steps, system::now_ms())?) {
                (Want::Named(name), Choice::Wait(None)) => Err(PoolError::Ended(name.to_owned())),
                (_, Choice::Take(..)) => {
                    let taken = pool.store.try_update(|latest| self.take(latest, &steps, system::now_ms()))?;
                    taken.as_ref().into_iter().for_each(|(member, how)| {
                        registered.set(false);
                        Self::announce_take(member, how);
                    });
                    Ok(taken.map_or(Continue(noticed), Break))
                }
                (Want::Own | Want::Spare | Want::Named(_), Choice::Wait(holder)) => self.wait_for(&state, &registered, since, holder, noticed).map(Continue),
            }
        })
    }

    fn announce_take(member: &Member, how: &How) {
        match how {
            How::Own => {}
            How::Spare => output::note(format_args!("using the free sandbox {}", member.name)),
            How::Borrowed => member.affinity.as_deref().into_iter().for_each(|owner| output::note(format_args!("borrowing {} from {owner} until this command ends", member.name))),
        }
    }

    fn wait_for(&self, state: &ProjectState, registered: &Cell<bool>, since: u64, holder: Option<&Member>, noticed: Option<Instant>) -> Result<Option<Instant>, PoolError> {
        const OVERLAP: Duration = Duration::from_secs(10);
        const FIRST_NOTICE: Duration = Duration::from_secs(2);
        const NOTICE_INTERVAL: Duration = Duration::from_mins(1);
        let pool = self.pool;
        let now = system::now_ms();
        let refused = (!self.want.is_named()).then(|| state.refusal_for(&pool.requirements)).flatten().filter(|refusal| refusal.at >= since && supply::lacks(state, &pool.requirements, now, 1));
        refused.map_or(Ok(()), |refusal| Err(PoolError::Refused(refusal.clone())))?;
        let condition = || match holder {
            Some(member) => format!("{} is held by {}", member.name, member.holders().join(", ")),
            None if state.has_no_start(now) => "no start is left, and no compatible sandbox is available".to_owned(),
            None => "none is ready".to_owned(),
        };
        (self.began.elapsed() < pool.project.settings.acquire_wait()).ok_or_else(|| match holder {
            Some(member) if member.busy() => PoolError::MemberInUse { action: "use", name: member.name.clone(), holders: member.holders() },
            _ => PoolError::NotReady { project: pool.project.name.clone(), waited: wait::seconds(pool.project.settings.acquire_wait()), condition: condition() },
        })?;
        let noticed = (self.began.elapsed() >= FIRST_NOTICE && noticed.is_none_or(|at| at.elapsed() >= NOTICE_INTERVAL))
            .then(|| {
                output::note(format_args!("waiting for a sandbox of {}: {}", pool.project.name, condition()));
                Instant::now()
            })
            .or(noticed);
        (!self.want.is_named() && !state.has_no_start(now) && (holder.is_none() || self.began.elapsed() >= OVERLAP)).then(|| self.request_supply(state, registered)).transpose()?;
        thread::sleep(wait::poll_interval() / 5);
        Ok(noticed)
    }

    fn request_supply(&self, state: &ProjectState, registered: &Cell<bool>) -> Result<(), StateError> {
        let registers = !registered.replace(true);
        registers.then(|| self.waits(true)).transpose()?;
        let awaiting_more = || {
            let now = system::now_ms();
            let requirements = &self.pool.requirements;
            supply::lacks(state, requirements, now, state.requesting(requirements, now))
        };
        (registers || awaiting_more()).then(|| supply::request(&self.pool.store, &self.pool.project));
        Ok(())
    }

    fn waits(&self, waits: bool) -> Result<(), StateError> {
        let pid = std::process::id();
        let surplus = self.pool.store.update(|pool| {
            let mut runs_since = system::liveness();
            pool.requests.retain(|&held, request| held != pid && runs_since(held, request.at));
            waits.then(|| {
                let request = Request { at: system::now_ms(), workspace: self.want.is_own().then(|| self.workspace.clone()), requirements: self.pool.requirements.clone() };
                pool.requests.insert(pid, request)
            });
            !waits && supply::is_due(pool, self.pool, system::now_ms())
        })?;
        surplus.then(|| supply::request(&self.pool.store, &self.pool.project));
        Ok(())
    }

    fn connection(&self, member: &Member, id: &str) -> Result<(Target, bool, JoinSet<()>), PoolError> {
        let pool = self.pool;
        let target = transport::sandbox(pool.paths, id);
        let now = system::now_ms();
        let idle_seconds = pool.project.settings.idle_seconds();
        let remaining = member.auto_stop.map(|stop| stop.at_ms.saturating_sub(now));
        let renewal = idle_seconds
            .map_or(remaining.is_some(), |seconds| remaining.is_none_or(|left| left < millis(Duration::from_secs(seconds) / 2)))
            .then_some((idle_seconds, idle_seconds.is_some() && remaining.is_some()));
        let reachable = target.reachable();
        let urgent = remaining.is_some_and(|left| left < millis(Duration::from_mins(2)));
        let warm = reachable && (!urgent || renewal.is_none());
        let mut tasks = JoinSet::new();
        match (renewal, warm) {
            (Some((ttl, extend_only)), true) => {
                let (provider, store, sandbox) = (pool.provider.clone(), pool.store.clone(), id.to_owned());
                tasks.spawn_blocking(move || {
                    lease::set_ttl(&provider, &store, &sandbox, ttl, extend_only).map_or_else(|error| output::note(format_args!("could not update the stop time of {sandbox}: {error}")), drop);
                });
            }
            (Some((ttl, extend_only)), false) => drop(lease::set_ttl(&pool.provider, &pool.store, id, ttl, extend_only)?),
            (None, _) => {}
        }
        (!reachable).then(|| pool.connect(&target)).transpose()?;
        Ok((target, warm, tasks))
    }

    fn recover(&self, member: &Member, id: &str, error: PoolError) -> Result<(), PoolError> {
        self.pool.release()?;
        let ended = error.try_as_provider_ref().is_some_and(|refused| refused.is_missing() || *refused.kind() == ErrorKind::NotRunning);
        let passes = (ended || error.is_ssh_unreachable() || error.is_ssh()) && self.began.elapsed() < self.pool.project.settings.acquire_wait();
        let (unreachable, tried) = (!ended && passes).then(|| self.other_connections(id)).transpose()?.unwrap_or_default();
        match self.want {
            _ if !passes => Err(error),
            _ if unreachable > 0 && (unreachable + 1) * 2 > tried => Err(PoolError::Outage { name: member.name.clone(), reason: Box::new(error), unreachable, tried }),
            Want::Named(_) => lease::mark_broken(&self.pool.store, id, &error).and(Err(PoolError::Ended(member.name.clone()))),
            Want::Own | Want::Spare => {
                output::note(format_args!("{}: {error}; looking for another sandbox", member.name));
                lease::mark_broken(&self.pool.store, id, &error)
            }
        }
    }

    fn other_connections(&self, id: &str) -> Result<(usize, usize), PoolError> {
        const OUTAGE_PROBES: usize = 4;
        let (now, state) = (system::now_ms(), self.pool.store.load()?);
        let usable = state.members.iter().filter(|member| member.is_usable(now)).sorted_by_key(|member| Reverse(member.last_used_at));
        let targets = usable.filter_map(|member| member.id.as_deref()).filter(|&other| other != id).map(|other| transport::sandbox(self.pool.paths, other));
        let configured = targets
            .filter_map(|target| fs_err::exists(&target.config).map(|exists| exists.then_some(target)).transpose())
            .take(OUTAGE_PROBES)
            .collect::<Result<Vec<_>, _>>()
            .map_err(TransferError::io("reading SSH configuration"))?;
        Ok(thread::scope(|scope| {
            let probes = configured.into_iter().map(|target| scope.spawn(move || target.reachable())).collect_vec();
            let tried = probes.len();
            (probes.into_iter().map(|probe| probe.join().unwrap_or_else(|panicked| resume_unwind(panicked))).filter(|reached| !reached).count(), tried)
        }))
    }
}

#[derive(Debug)]
pub(crate) struct Taken {
    pub(crate) member: Member,
    pub(crate) target: Target,
    pub(crate) acquired: &'static str,
    pub(crate) warm: bool,
    pub(crate) waited: Duration,
    renewal: JoinSet<()>,
}

impl Taken {
    pub(crate) fn acquire(pool: &Pool<'_>, want: Want<'_>, lease: Option<&Lease>) -> Result<Self, PoolError> {
        let request = Acquisition { pool, want, lease, workspace: pool.workspace.key(), began: Instant::now() };
        wait::settle(Duration::ZERO, &mut |unreached| {
            let (member, how) = request.ready()?;
            let waited = request.began.elapsed().saturating_sub(unreached);
            let connecting = Instant::now();
            let id = member.id.as_deref().ok_or_else(|| PoolError::Ended(member.name.clone()))?;
            match request.connection(&member, id) {
                Ok((target, warm, renewal)) => {
                    let created = member.start.as_ref().filter(|start| member.last_used_at.saturating_sub(start.at) <= millis(waited));
                    let acquired = created.map_or((&how).into(), |_| "created");
                    Ok(Break(Self { member, target, acquired, warm, waited, renewal }))
                }
                Err(error) => request.recover(&member, id, error).map(|()| Continue(unreached + connecting.elapsed())),
            }
        })
    }

    pub(crate) fn renewed(&mut self) { Handle::current().block_on(core::mem::take(&mut self.renewal).join_all()); }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn check_owner(member: &Member, workspace: &str) -> Result<(), PoolError> {
    let pid = std::process::id();
    let borrowed = || member.live_leases().any(|lease| lease.pid == pid && lease.workspace.as_deref() == Some(workspace));
    member.affinity.as_deref().filter(|&owner| owner != workspace && !borrowed()).map_or(Ok(()), |owner| Err(PoolError::OtherWorkspace { name: member.name.clone(), owner: owner.to_owned() }))
}

pub(crate) fn check_idle(member: &Member, action: &'static str) -> Result<(), PoolError> {
    match member.holders() {
        holders if holders.is_empty() => Ok(()),
        holders => Err(PoolError::MemberInUse { action, name: member.name.clone(), holders }),
    }
}

pub(crate) fn release_workspace(pool: &mut ProjectState, workspace: &str) -> Result<(bool, Option<Member>), PoolError> {
    pool.pool().find(|member| member.leased_to(workspace)).map(|member| check_idle(member, "release")).transpose()?;
    let own = pool.members.iter_mut().find(|member| member.role == Role::Pool && member.affinity.as_deref() == Some(workspace));
    let released = own
        .map(|member| {
            check_idle(member, "release")?;
            member.affinity = None;
            member.drop_dead_leases();
            Ok::<_, PoolError>(member.clone())
        })
        .transpose()?;
    let forgotten = pool
        .members
        .iter_mut()
        .filter(|member| member.role == Role::Pool && member.last_workspace.as_deref() == Some(workspace) && !member.busy())
        .filter_map(|member| member.last_workspace.take())
        .count();
    Ok((released.is_some() || forgotten != 0, released))
}
