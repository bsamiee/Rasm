use core::cmp::Reverse;
use core::iter;
use core::time::Duration;
use std::collections::{BTreeMap, BTreeSet};
use std::fs::File;
use std::thread;

use itertools::{Either, Itertools as _};
use jiff::Timestamp;
use rasm_boat::{Sandbox, SandboxState};
use tokio::runtime::Handle;
use tokio::time::Instant;

use super::{LABEL_PROJECT, LABEL_ROLE, Pool, PoolError, lease, millis, provision, stale_start, wait};
use crate::errors::{AppError, Failure};
use crate::project::Definition;
use crate::provider::ObservedEnvironment;
use crate::runs::{self, Removal, Supplied};
use crate::state::{AutoStop, BringingUp, Creation, Member, ProjectState, Refusal, Role, StateError, Step, Store};
use crate::{output, system, telemetry};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Default)]
struct Plan {
    launch: Vec<Member>,
    renew: Vec<String>,
    discard: Vec<(Member, Removal)>,
    ttl: Option<u64>,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn incoming(member: &Member, environment: Option<&str>) -> bool {
    member.claimed().is_some_and(|claim| claim.step != Step::Deleting) && member.broken.is_none() && member.is_unowned() && member.serves(environment) && member.live_leases().next().is_none()
}

pub(super) fn available(state: &ProjectState, project: &Definition, now: u64) -> usize {
    let environment = project.config.sandbox.environment.as_deref();
    state.pool().filter(|member| incoming(member, environment) || member.is_ready_spare(now) && member.serves(environment)).count()
}

pub(super) fn deficit(state: &ProjectState, project: &Definition, now: u64) -> usize {
    let environment = project.config.sandbox.environment.as_deref();
    let ready = state.pool().filter(|member| member.is_ready_spare(now) && member.serves(environment)).count();
    state.waiting(environment, now).saturating_sub(ready)
}

pub(super) fn awaited(state: &ProjectState, project: &Definition, now: u64) -> bool {
    let environment = project.config.sandbox.environment.as_deref();
    let connecting = state.pool().filter(|member| member.bringing_up.as_ref().is_some_and(|claim| claim.step == Step::Connecting) && incoming(member, environment));
    deficit(state, project, now) > connecting.count()
}

pub(super) fn needed(state: &ProjectState, project: &Definition, member: &Member, now: u64) -> bool {
    let environment = project.config.sandbox.environment.as_deref();
    !state.has_no_start(now)
        && state
            .pool()
            .filter(|candidate| incoming(candidate, environment))
            .sorted_by_key(|candidate| candidate.id.is_none())
            .take(deficit(state, project, now))
            .any(|candidate| candidate.id.is_none() && candidate.create_key == member.create_key)
}

pub(crate) fn active<'state>(state: &'state ProjectState, project: &Definition, now: u64) -> BTreeSet<&'state str> {
    let recent = |at| project.settings.idle_ms().is_none_or(|idle| now.saturating_sub(at) < idle / 2);
    state
        .pool()
        .filter(|member| !member.is_unowned() && !member.deleting() && member.broken.is_none() && (member.busy() || member.running(now) && recent(member.last_used_at)))
        .filter_map(|member| member.affinity.as_deref())
        .collect()
}

fn useful(member: &Member, owners: &BTreeSet<&str>, environment: Option<&str>) -> bool {
    member.commands > 0 && member.last_workspace.as_deref().is_some_and(|owner| owners.contains(owner)) && member.serves(environment)
}

pub(super) fn is_due(state: &ProjectState, project: &Definition, now: u64) -> bool {
    let limited = state.has_no_start(now);
    let ttl = lease::idle_ttl(&project.settings, limited);
    let idle = || state.pool().filter(|member| member.is_idle(now));
    idle().any(|member| member.auto_stop.is_some() != ttl.is_some())
        || (!limited && {
            let waiting = state.waiting(project.config.sandbox.environment.as_deref(), now);
            let free = idle().filter(|member| member.is_unowned()).count();
            state.requesting(project.config.sandbox.environment.as_deref(), now) > available(state, project, now)
                || free > waiting && {
                    let owners = active(state, project, now);
                    let useful = idle().filter(|member| member.is_unowned() && useful(member, &owners, project.config.sandbox.environment.as_deref())).count();
                    free - waiting > useful.min(project.settings.spares as usize)
                }
        })
}

fn plan(state: &mut ProjectState, project: &Definition, listed: &BTreeMap<&str, &Sandbox>, now: u64) -> Plan {
    let waiting = state.waiting(project.config.sandbox.environment.as_deref(), now);
    let limited = state.has_no_start(now);
    let ttl = lease::idle_ttl(&project.settings, limited);
    let environment = project.config.sandbox.environment.as_deref();
    let owners = active(state, project, now);
    let running = |member: &Member| member.id.as_deref().and_then(|id| listed.get(id)).is_some_and(|sandbox| sandbox.state == SandboxState::Running);
    let free = state.pool().filter(|member| !member.busy() && !member.deleting() && member.broken.is_none() && (member.running(now) || running(member)));
    let (owned, spares): (Vec<_>, Vec<_>) = free.partition(|member| !member.is_unowned());
    let useful = |member: &Member| useful(member, &owners, environment);
    let serves = |member: &Member| limited || member.serves(environment);
    let ranked = spares.into_iter().sorted_by_cached_key(|member| Reverse((serves(member), useful(member), member.last_used_at))).collect_vec();
    let ready = ranked.iter().take_while(|member| serves(member)).count().min(waiting);
    let spare = ranked[ready..].iter().take_while(|member| serves(member) && useful(member)).take(project.settings.spares as usize).count();
    let (kept, surplus) = ranked.split_at(match state.starts_free_at {
        Some(until) if until > now => ranked.len(),
        _ => ready + spare,
    });
    let renew = iter::chain(owned, kept.iter().copied()).filter(|member| member.auto_stop.is_some() != ttl.is_some() || !member.running(now)).filter_map(|member| member.id.clone()).collect();
    let surplus = surplus.iter().filter(|member| running(member)).filter_map(|member| member.id.clone()).collect_vec();
    let live = state.pool().filter(|member| member.busy() || member.running(now) || running(member)).count();
    let incoming = state.pool().filter(|member| incoming(member, environment)).count();
    let missing = state.requesting(environment, now).saturating_sub(incoming + ready);
    let headroom = (project.settings.max_sandboxes as usize).saturating_sub(live);
    let names = (!limited).then(|| state.vacancies(&project.name, missing.min(headroom))).into_iter().flatten();
    let launch = names
        .map(|name| {
            let member = state.add(name, Role::Pool, now);
            member.bringing_up = Some(BringingUp::new(Step::Checking, now));
            member.clone()
        })
        .collect();
    let discard = surplus
        .into_iter()
        .filter_map(|id| {
            let member = state.find_mut(&id)?;
            member.bringing_up = Some(BringingUp::new(Step::Deleting, now));
            Some((member.clone(), Removal::Unneeded))
        })
        .collect();
    Plan { launch, renew, discard, ttl }
}

pub(crate) fn try_lock(store: &Store) -> Result<Option<File>, StateError> { store.try_lock("supply") }

pub(crate) fn request(store: &Store, project: &Definition) {
    let ask = |lock| {
        drop(lock);
        lease::detach(iter::chain(["supply", project.name.as_str()], project.revision.as_deref()));
    };
    try_lock(store).map_or_else(|error| output::note(format_args!("warning: cannot look for a supply helper: {error}")), |available| available.into_iter().for_each(ask));
}

fn swept(pool: &Pool<'_>, state: &mut ProjectState, listed: &BTreeMap<&str, &Sandbox>, now: u64) -> Vec<(Member, Removal)> {
    let found = |member: &Member| member.id.as_deref().and_then(|id| listed.get(id));
    state.members.retain(|member| member.busy() || member.id.is_some() && (found(member).is_some() || now.saturating_sub(member.created_at) <= millis(Duration::from_mins(2))));
    let (known, pending): (BTreeSet<_>, BTreeSet<_>) = state.members.iter().partition_map(|member| match &member.id {
        Some(id) => Either::Left(id.as_str()),
        None => Either::Right(member.name.as_str()),
    });
    let is_known = |sandbox: &Sandbox| known.contains(sandbox.id.as_str()) || sandbox.name.as_deref().is_some_and(|name| pending.contains(name));
    let candidates = listed.values().copied().filter(|sandbox| !is_known(sandbox)).collect_vec();
    let history = (!candidates.is_empty())
        .then(|| runs::past(pool.paths, &pool.project.name, |entry| candidates.iter().any(|sandbox| entry.ran_on(&sandbox.id) || entry.removed(&sandbox.id))))
        .transpose()
        .unwrap_or_else(|error| {
            output::note(format_args!("could not recover run history for {}: {error}", pool.project.name));
            None
        });
    let records = history.as_deref();
    let record = |sandbox: &Sandbox| {
        let ran = records.into_iter().flatten().filter(|entry| entry.ran_on(&sandbox.id));
        Member {
            environment: Some(ObservedEnvironment::from(sandbox)),
            id: Some(sandbox.id.clone()),
            create_key: Creation::Existing(sandbox.id.clone()),
            name: sandbox.name.clone().unwrap_or_else(|| sandbox.id.clone()),
            last_workspace: ran.clone().find_map(|entry| entry.workspace.clone()),
            created_at: sandbox.created_at.map_or(now, system::milliseconds),
            commands: ran.count(),
            auto_stop: sandbox.auto_stop_at.map(system::milliseconds).map(|at_ms| AutoStop { at_ms, ttl_seconds: at_ms.saturating_sub(now) / 1000 }),
            ..Member::default()
        }
    };
    let unrecorded = candidates.into_iter().filter(|sandbox| records.is_some_and(|entries| !entries.iter().any(|entry| entry.removed(&sandbox.id)))).filter_map(|sandbox| {
        let is_pool = sandbox.labels.get(LABEL_ROLE).is_some_and(|role| role == Role::Pool.into_str());
        match sandbox.state {
            SandboxState::Starting if stale_start(sandbox, now) => Some(Either::Right((record(sandbox), Removal::StartFailed))),
            SandboxState::Starting | SandboxState::Running if is_pool => Some(Either::Left(record(sandbox))),
            SandboxState::Running | SandboxState::Stopped | SandboxState::Error => Some(Either::Right((record(sandbox), Removal::Unrecorded))),
            SandboxState::Starting | SandboxState::Stopping | SandboxState::Cancelled => None,
        }
    });
    let (adopted, mut discarded): (Vec<Member>, Vec<(Member, Removal)>) = unrecorded.partition_map(core::convert::identity);
    state.members.extend(discarded.iter_mut().map(|(orphan, _)| {
        orphan.bringing_up = Some(BringingUp::new(Step::Deleting, now));
        orphan.clone()
    }));
    discarded.extend(state.members.iter_mut().filter(|member| !member.busy()).filter_map(|member| {
        let sandbox = found(member)?;
        let reason = match sandbox.state {
            SandboxState::Starting if stale_start(sandbox, now) => Some(Removal::StartFailed),
            SandboxState::Stopped | SandboxState::Error | SandboxState::Cancelled => Some(Removal::Stopped),
            SandboxState::Running if member.role == Role::Builder => Some(Removal::Builder),
            SandboxState::Running | SandboxState::Starting | SandboxState::Stopping if member.deleting() => Some(Removal::Unneeded),
            SandboxState::Running => member.broken.as_ref().map(|_| Removal::Broken),
            SandboxState::Starting | SandboxState::Stopping => None,
        }?;
        member.bringing_up = Some(BringingUp::new(Step::Deleting, now));
        Some((member.clone(), reason))
    }));
    state.members.extend(adopted);
    discarded
}

pub(crate) fn replenish(pool: &Pool<'_>, lock: File) -> Result<(), AppError> {
    let listed = wait::retry(|| pool.provider.sandboxes([(LABEL_PROJECT, pool.project.name.as_str())], None).collect::<Result<Vec<_>, _>>());
    let by_id = listed.iter().flatten().map(|sandbox| (sandbox.id.as_str(), sandbox)).collect();
    let (spent, Plan { launch, renew, discard, ttl }) = pool.store.update(|state| {
        let now = system::now_ms();
        let spent = match &listed {
            Ok(_) => swept(pool, state, &by_id, now),
            Err(error) => {
                output::note(format_args!("cannot list the sandboxes, so none is swept: {error}"));
                Vec::new()
            }
        };
        (spent, plan(state, &pool.project, &by_id, now))
    })?;
    drop(lock);
    let runtime = Handle::current();
    let launch_one = |member: &Member| {
        let _entered = runtime.enter();
        start(pool, member).unwrap_or_else(|error| output::note(format_args!("{}: {error}", member.name)));
    };
    let retire = |(member, reason): (Member, Removal)| {
        pool.discard(&member, reason).map_or_else(|error| output::note(format_args!("could not delete {}: {error}", member.name)), drop);
    };
    let renew_one = |id: &str| {
        wait::retry(|| lease::set_ttl(&pool.provider, &pool.store, id, ttl, false)).map_or_else(|error| output::note(format_args!("could not update the stop time of {id}: {error}")), drop);
    };
    thread::scope(|scope| {
        launch.iter().for_each(|member| {
            scope.spawn(|| launch_one(member));
        });
        renew.iter().map(String::as_str).for_each(renew_one);
        iter::chain(spent, discard).for_each(retire);
    });
    Ok(())
}

fn start(pool: &Pool<'_>, member: &Member) -> Result<(), AppError> {
    let (started, began) = (Timestamp::now(), Instant::now());
    let brought = provision::provision(pool, member).map_err(AppError::from);
    let failure = brought.as_ref().err();
    let error = failure.map(|failed| failed.message().to_owned());
    let spent = failure.is_some_and(|failed| matches!(failed.cause.as_ref(), Failure::Pool(PoolError::StartsSpent { .. })));
    let (held, reason, day) = pool.store.try_update(|state| {
        let now = system::now_ms();
        let reason = match error.as_ref() {
            Some(message) => {
                (!spent).then(|| state.refusal = Some(Refusal { at: now, message: message.clone() }));
                Some(Removal::StartFailed)
            }
            None => (matches!(brought, Ok(None)) || deficit(state, &pool.project, now) == 0).then_some(Removal::Unneeded),
        };
        let held = state.claim_mut(&member.create_key).ok_or(PoolError::NoLease)?;
        held.bringing_up = reason.map(|_| BringingUp::new(Step::Deleting, now));
        Ok::<_, PoolError>((held.clone(), reason, state.limits_cache.as_ref().and_then(|limits| limits.starts.day)))
    })?;
    let elapsed = began.elapsed();
    let appended = (held.id.is_some() || error.is_some()).then(|| {
        let supplied = Supplied::of(system::milliseconds(started), &pool.project.name, &held, elapsed, error, day);
        let written = runs::append(pool.paths, &supplied);
        telemetry::emit_supply(&supplied, started, elapsed);
        written
    });
    reason.map(|reason| pool.discard(&held, reason)).transpose()?;
    appended.transpose()?;
    match brought {
        Err(failed) if !spent => Err(failed),
        _ => Ok(()),
    }
}
