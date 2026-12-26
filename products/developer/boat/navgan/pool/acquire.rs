use core::cell::{Cell, LazyCell};
use core::cmp::Reverse;
use core::mem::DropGuard;
use core::ops::ControlFlow::{Break, Continue};
use core::time::Duration;
use std::collections::BTreeSet;
use std::panic::resume_unwind;
use std::thread;
use std::time::Instant;

use itertools::Itertools as _;
use rasm_boat::ErrorKind;
use rasm_ssh::Target;
use tokio::task::spawn_blocking;

use super::{Pool, PoolError, Taken, connect, lease, millis, supply, wait};
use crate::account::Settings;
use crate::state::{Lease, Member, ProjectState, Role, StateError};
use crate::{output, system, transport};

// --- [VALUES] --------------------------------------------------------------------------

pub(crate) const OVERLOADED_PERCENT: u8 = 15;
const OUTAGE_PROBES: usize = 4;
const OVERLAP: Duration = Duration::from_secs(10);
const FIRST_NOTICE: Duration = Duration::from_secs(2);
const NOTICE_INTERVAL: Duration = Duration::from_mins(1);
const URGENT_TTL: Duration = Duration::from_mins(2);

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Want {
    Own,
    Spare,
    Named(String),
}

#[derive(Debug, Clone, PartialEq, Eq, strum::IntoStaticStr)]
#[strum(serialize_all = "lowercase")]
enum How {
    Own,
    Spare,
    Taken { from: String },
}

enum Choice<'pool> {
    Take(&'pool Member, How),
    Wait(Option<&'pool Member>),
}

struct Caller<'run, F> {
    workspace: &'run str,
    environment: Option<&'run str>,
    lease: Option<&'run Lease>,
    steps: LazyCell<BTreeSet<String>, F>,
}

impl Want {
    fn choose<'pool, F>(&self, pool: &'pool ProjectState, caller: &Caller<'_, F>, settings: &Settings, now: u64) -> Option<Choice<'pool>>
    where F: FnOnce() -> BTreeSet<String> {
        let shared = caller.lease.is_none_or(|lease| lease.shared);
        let held = match self {
            Self::Own => pool.working_member(caller.workspace, None),
            Self::Named(key) => Some(pool.working_member(caller.workspace, Some(key))?),
            Self::Spare => None,
        };
        let fit = |member: &Member| {
            let prepared = member.steps.as_ref().map_or(0, |done| done.intersection(&caller.steps).count());
            (member.last_workspace.as_deref() == Some(caller.workspace), prepared, member.last_workspace.is_none())
        };
        let no_start = pool.has_no_start(now);
        let serves = |member: &Member| no_start || member.serves(caller.environment);
        let spare = || {
            pool.pool()
                .filter(|member| member.is_ready_spare(now) && serves(member))
                .max_by_key(|member| (!settings.is_slow(member.thread_mib_per_second).unwrap_or_default() && !member.is_overloaded(), fit(member), recency(member, caller.workspace)))
        };
        let idle = || {
            let member = pool.pool().filter(|member| no_start && member.is_idle(now)).max_by_key(|member| (fit(member), Reverse(member.last_used_at)))?;
            Some(Choice::Take(member, How::Taken { from: member.affinity.clone()? }))
        };
        let other = || spare().map(|member| Choice::Take(member, How::Spare)).or_else(idle);
        Some(match held {
            Some(member) if member.is_usable(now) && (shared || !member.is_occupied()) && (matches!(self, Self::Named(_)) || serves(member)) => Choice::Take(member, How::Own),
            Some(member) if matches!(self, Self::Named(_)) => Choice::Wait(Some(member).filter(|member| member.is_usable(now))),
            _ => other().unwrap_or_else(|| Choice::Wait(held.filter(|member| member.is_occupied()))),
        })
    }

    fn take<F>(&self, pool: &mut ProjectState, caller: &Caller<'_, F>, settings: &Settings, now: u64) -> Result<Option<(Member, How)>, PoolError>
    where F: FnOnce() -> BTreeSet<String> {
        let pid = std::process::id();
        let Caller { workspace, lease, .. } = caller;
        match self.choose(pool, caller, settings, now) {
            Some(Choice::Take(chosen, how)) => {
                matches!(self, Self::Named(_)).then(|| check_owner(chosen, workspace)).transpose()?;
                let key = chosen.create_key.clone();
                let owns = *self == Self::Own && pool.working_member(workspace, None).is_none_or(|own| own.create_key == key || !own.is_occupied());
                pool.drop_leases_of(pid);
                pool.members.iter_mut().filter(|member| owns && member.affinity.as_deref() == Some(*workspace)).for_each(|member| member.affinity = None);
                let taken = pool.find_mut(&key).map(|member| {
                    (!matches!(self, Self::Named(_))).then(|| member.affinity = owns.then(|| (*workspace).to_owned()));
                    lease.iter().for_each(|lease| member.hold(lease, Some(workspace), now));
                    (member.last_workspace, member.last_used_at) = (Some((*workspace).to_owned()), now);
                    (member.clone(), how)
                });
                pool.waiting.remove(&pid);
                pool.waiting_workspaces.remove(&pid);
                Ok(taken)
            }
            Some(Choice::Wait(_)) | None => Ok(None),
        }
    }
}

pub(super) struct Acquisition<'request, 'host> {
    pub(super) pool: &'request Pool<'host>,
    pub(super) want: &'request Want,
    pub(super) lease: Option<&'request Lease>,
    pub(super) workspace: String,
    pub(super) began: Instant,
}

impl Acquisition<'_, '_> {
    pub(super) fn run(&self) -> Result<Taken, PoolError> {
        wait::settle(Duration::ZERO, &mut |unreached| {
            let (member, how) = self.ready()?;
            let waited = self.began.elapsed().saturating_sub(unreached);
            let connecting = Instant::now();
            let id = member.id.as_deref().ok_or_else(|| PoolError::Ended(member.name.clone()))?;
            match self.connection(&member, id) {
                Ok((target, warm)) => {
                    let created = member.start.as_ref().is_some_and(|start| member.last_used_at.saturating_sub(start.at) <= millis(waited));
                    let acquired = match how {
                        _ if created => "created",
                        how => (&how).into(),
                    };
                    Ok(Break(Taken { member, target, acquired, warm, waited, connected: connecting.elapsed() + unreached }))
                }
                Err(error) => self.recover(&member, id, error).map(|()| Continue(unreached + connecting.elapsed())),
            }
        })
    }

    fn ready(&self) -> Result<(Member, How), PoolError> {
        let since = system::now_ms();
        let pool = self.pool;
        let caller = Caller {
            workspace: &self.workspace,
            environment: pool.project.config.sandbox.environment.as_deref(),
            lease: self.lease,
            steps: LazyCell::new(|| pool.project.step_digests(&pool.workspace.root, "HEAD").unwrap_or_default()),
        };
        let registered = DropGuard::new(Cell::new(false), |registered| drop(registered.get().then(|| self.waits(false))));
        let missing = || PoolError::NoMember {
            project: pool.project.name.clone(),
            key: match self.want {
                Want::Named(key) => key.clone(),
                Want::Own | Want::Spare => self.workspace.clone(),
            },
        };
        wait::settle(None::<Instant>, &mut |noticed| {
            let state = pool.store.load()?;
            match (self.want, self.want.choose(&state, &caller, &pool.project.settings, system::now_ms()).ok_or_else(missing)?) {
                (Want::Named(name), Choice::Wait(None)) => Err(PoolError::Ended(name.clone())),
                (_, Choice::Take(..)) => {
                    let taken = pool.store.try_update(|state| self.want.take(state, &caller, &pool.project.settings, system::now_ms()))?;
                    taken.as_ref().into_iter().for_each(|(member, how)| {
                        registered.set(false);
                        self.announce_take(member, how);
                    });
                    Ok(taken.map_or(Continue(noticed), Break))
                }
                (_, Choice::Wait(holder)) => self.wait_for(&state, &registered, since, holder, noticed).map(Continue),
            }
        })
    }

    fn announce_take(&self, member: &Member, how: &How) {
        match how {
            How::Own => {}
            How::Spare => output::note(format_args!("using the free sandbox {}", member.name)),
            How::Taken { from } => output::note(format_args!("taking over {} from {from} (it saves a start, and nothing uses it)", member.name)),
        }
    }

    fn wait_for(&self, state: &ProjectState, registered: &Cell<bool>, since: u64, holder: Option<&Member>, noticed: Option<Instant>) -> Result<Option<Instant>, PoolError> {
        let pool = self.pool;
        let refused = state.refusal.as_ref().filter(|refusal| refusal.at >= since && state.pool().all(|member| member.claimed().is_none()));
        refused.map_or(Ok(()), |refusal| Err(PoolError::Refused(refusal.message.clone())))?;
        let condition = || match holder {
            Some(member) => format!("{} is held by {}", member.name, member.holders().join(", ")),
            None if state.has_no_start(system::now_ms()) => "no start is left, and every sandbox is in use".to_owned(),
            None => "none is ready".to_owned(),
        };
        (self.began.elapsed() < pool.project.settings.acquire_wait()).ok_or_else(|| match holder {
            Some(member) if member.is_occupied() => PoolError::MemberInUse { action: "use", name: member.name.clone(), holders: member.holders() },
            _ => PoolError::NotReady { project: pool.project.name.clone(), waited: wait::seconds(pool.project.settings.acquire_wait()), condition: condition() },
        })?;
        let noticed = (self.began.elapsed() >= FIRST_NOTICE && noticed.is_none_or(|at| at.elapsed() >= NOTICE_INTERVAL))
            .then(|| {
                output::note(format_args!("waiting for a sandbox of {}: {}", pool.project.name, condition()));
                Instant::now()
            })
            .or(noticed);
        (matches!(self.want, Want::Own | Want::Spare) && !state.has_no_start(system::now_ms()) && (holder.is_none() || self.began.elapsed() >= OVERLAP))
            .then(|| self.request_supply(state, registered))
            .transpose()?;
        thread::sleep(wait::poll_interval() / 5);
        Ok(noticed)
    }

    fn request_supply(&self, state: &ProjectState, registered: &Cell<bool>) -> Result<(), StateError> {
        let registers = !registered.replace(true);
        registers.then(|| self.waits(true)).transpose()?;
        let awaiting_more = || {
            let waiting = state.waiting(self.pool.project.config.sandbox.environment.as_deref(), system::now_ms());
            waiting > 0 && supply::available(state, &self.pool.project, system::now_ms()) < waiting
        };
        (registers || awaiting_more()).then(|| supply::request(&self.pool.store, &self.pool.project.name));
        Ok(())
    }

    fn waits(&self, waits: bool) -> Result<(), StateError> {
        let pid = std::process::id();
        self.pool.store.update(|pool| {
            let mut runs_since = system::liveness();
            pool.waiting.retain(|held, since| *held != pid && runs_since(*held, *since));
            pool.waiting_workspaces.retain(|held, _| pool.waiting.contains_key(held));
            waits.then(|| pool.waiting.insert(pid, system::now_ms()));
            (waits && *self.want == Want::Own).then(|| pool.waiting_workspaces.insert(pid, self.workspace.clone()));
        })
    }

    fn connection(&self, member: &Member, id: &str) -> Result<(Target, bool), PoolError> {
        let pool = self.pool;
        let target = transport::sandbox(pool.paths, id);
        let now = system::now_ms();
        let ttl = lease::idle_ttl(&pool.project.settings, pool.store.load().is_ok_and(|state| state.has_no_start(now)));
        let remaining = member.auto_stop.map(|stop| stop.at_ms.saturating_sub(now));
        let renewal = match ttl {
            Some(ttl) => remaining.is_none_or(|left| left < ttl * 500),
            None => member.auto_stop.is_some(),
        }
        .then_some(ttl);
        let reachable = target.reachable();
        let urgent = remaining.is_some_and(|left| left < millis(URGENT_TTL));
        match (reachable, renewal) {
            (true, pending) if !urgent || pending.is_none() => {
                pending.into_iter().for_each(|ttl| {
                    let (provider, store, id) = (pool.provider.clone(), pool.store.clone(), id.to_owned());
                    drop(spawn_blocking(move || lease::set_ttl(&provider, &store, &id, ttl)));
                });
                Ok((target, true))
            }
            (reachable, pending) => {
                let renewed = pending.map(|ttl| lease::set_ttl(&pool.provider, &pool.store, id, ttl)).transpose();
                let connected = renewed.map_err(PoolError::from).and_then(|_| reachable.then_some(target).map_or_else(|| connect(pool.paths, &pool.provider, id, false), Ok));
                connected.map(|target| (target, false))
            }
        }
    }

    fn recover(&self, member: &Member, id: &str, error: PoolError) -> Result<(), PoolError> {
        self.pool.release()?;
        let ended = matches!(&error, PoolError::Provider(refused) if matches!(refused.kind(), ErrorKind::NotFound | ErrorKind::NotRunning));
        let passes = (ended || error.is_unusable()) && self.began.elapsed() < self.pool.project.settings.acquire_wait();
        let (unreachable, tried) = (!ended && passes).then(|| self.other_connections(id)).unwrap_or_default();
        match self.want {
            _ if !passes => Err(error),
            _ if is_outage(unreachable + 1, tried + 1) => Err(PoolError::Outage { name: member.name.clone(), reason: error.to_string(), unreachable, tried }),
            Want::Named(_) => lease::mark_broken(&self.pool.store, id, &error.to_string()).and(Err(PoolError::Ended(member.name.clone()))),
            Want::Own | Want::Spare => {
                output::note(format_args!("{}: {error}; looking for another sandbox", member.name));
                lease::mark_broken(&self.pool.store, id, &error.to_string())
            }
        }
    }

    fn other_connections(&self, id: &str) -> (usize, usize) {
        let (now, state) = (system::now_ms(), self.pool.store.load().unwrap_or_default());
        let usable = state.members.iter().filter(|member| member.is_usable(now)).sorted_by_key(|member| Reverse(member.last_used_at));
        let targets = usable.filter_map(|member| member.id.as_deref()).filter(|other| *other != id).map(|other| transport::sandbox(self.pool.paths, other));
        thread::scope(|scope| {
            let probes = targets.filter(|target| target.config().exists()).take(OUTAGE_PROBES).map(|target| scope.spawn(move || target.reachable())).collect_vec();
            let tried = probes.len();
            (probes.into_iter().map(|probe| probe.join().unwrap_or_else(|panicked| resume_unwind(panicked))).filter(|reached| !reached).count(), tried)
        })
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const fn is_outage(failing: usize, running: usize) -> bool { failing >= 2 && failing * 2 >= running }

fn recency(member: &Member, workspace: &str) -> u64 {
    match member.last_workspace.as_deref() {
        Some(previous) if previous == workspace => member.last_used_at,
        _ => u64::MAX - member.last_used_at,
    }
}

fn check_owner(member: &Member, workspace: &str) -> Result<(), PoolError> {
    let affinity = member.affinity.as_deref();
    affinity.filter(|owner| *owner != workspace).map_or(Ok(()), |owner| Err(PoolError::OtherWorkspace { name: member.name.clone(), owner: owner.to_owned() }))?;
    member.live_leases().any(|lease| lease.workspace.as_deref().or(affinity) != Some(workspace)).then(|| check_idle(member, "use")).transpose().map(drop)
}

pub(crate) fn check_idle(member: &Member, action: &'static str) -> Result<(), PoolError> {
    match member.holders() {
        holders if holders.is_empty() => Ok(()),
        holders => Err(PoolError::MemberInUse { action, name: member.name.clone(), holders }),
    }
}

pub(crate) fn release_workspace(pool: &mut ProjectState, workspace: &str) -> Result<Option<Member>, PoolError> {
    let own = pool.members.iter_mut().find(|member| member.role == Role::Pool && member.affinity.as_deref() == Some(workspace));
    let released = own
        .map(|member| {
            check_idle(member, "release")?;
            member.affinity = None;
            member.drop_dead_leases();
            Ok::<_, PoolError>(member.clone())
        })
        .transpose()?;
    pool.members.iter_mut().filter(|member| !member.busy() && member.last_workspace.as_deref() == Some(workspace)).for_each(|member| member.last_workspace = None);
    Ok(released)
}
