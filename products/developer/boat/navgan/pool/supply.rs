use core::cmp::Reverse;
use core::time::Duration;
use std::collections::{BTreeMap, BTreeSet};
use std::fs::File;
use std::thread;
use std::time::{Instant, SystemTime};

use itertools::{Either, Itertools as _};
use rasm_boat::{Sandbox, SandboxState};
use tokio::runtime::Handle;

use super::{LABEL_PROJECT, LABEL_ROLE, Pool, PoolError, lease, millis, provision, wait};
use crate::errors::AppError;
use crate::project::Definition;
use crate::runs::{self, Removal, Supplied};
use crate::state::{AutoStop, BringingUp, Member, ProjectState, Refusal, Role, StateError, Step, Store};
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

fn active<'state>(state: &'state ProjectState, project: &Definition, now: u64) -> BTreeSet<&'state str> {
    let recent = |at| project.settings.idle_ms().is_none_or(|idle| now.saturating_sub(at) < idle / 2);
    state.pool().filter(|member| !member.is_unowned() && (member.busy() || member.running(now) && recent(member.last_used_at))).filter_map(|member| member.affinity.as_deref()).collect()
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
            waiting > 0 && waiting > available(state, project, now)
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
    let free = state.pool().filter(|member| !member.busy() && member.broken.is_none() && (member.running(now) || running(member)));
    let (owned, spares): (Vec<_>, Vec<_>) = free.partition(|member| !member.is_unowned());
    let useful = |member: &Member| useful(member, &owners, environment);
    let serves = |member: &Member| limited || member.serves(environment);
    let ranked = spares.into_iter().sorted_by_cached_key(|member| Reverse((serves(member), useful(member), member.last_used_at))).collect_vec();
    let ready = ranked.iter().take_while(|member| serves(member)).count().min(waiting);
    let spare = ranked[ready..].iter().take_while(|member| serves(member) && useful(member)).take(project.settings.spares as usize).count();
    let (kept, surplus) = ranked.split_at(match limited {
        true => ranked.len(),
        false => ready + spare,
    });
    let renew = owned.into_iter().chain(kept.iter().copied()).filter(|member| member.auto_stop.is_some() != ttl.is_some() || !member.running(now)).filter_map(|member| member.id.clone()).collect();
    let surplus = surplus.iter().filter(|member| running(member)).filter_map(|member| member.id.clone()).collect_vec();
    let live = state.pool().filter(|member| member.busy() || member.running(now) || running(member)).count();
    let incoming = state.pool().filter(|member| incoming(member, environment)).count();
    let missing = waiting.saturating_sub(incoming + ready);
    let headroom = (project.settings.max_sandboxes as usize).saturating_sub(live);
    let names = state.vacancies(&project.name, match limited {
        true => 0,
        false => missing.min(headroom),
    });
    let launch = names
        .into_iter()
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

pub(crate) fn request(store: &Store, project: &str) {
    match try_lock(store) {
        Ok(Some(lock)) => {
            drop(lock);
            lease::detach(&["supply", project]);
        }
        Ok(None) => {}
        Err(error) => output::note(format_args!("warning: cannot look for a supply helper: {error}")),
    }
}

fn swept(pool: &Pool<'_>, state: &mut ProjectState, listed: &BTreeMap<&str, &Sandbox>, now: u64) -> Vec<(Member, Removal)> {
    let found = |member: &Member| member.id.as_deref().and_then(|id| listed.get(id));
    state.members.retain(|member| member.busy() || found(member).is_some() || now.saturating_sub(member.created_at) <= millis(Duration::from_mins(2)));
    let known: BTreeSet<&str> = state.members.iter().map(|member| member.id.as_deref().unwrap_or(&member.name)).collect();
    let is_known = |sandbox: &Sandbox| known.contains(sandbox.id.as_str()) || sandbox.name.as_deref().is_some_and(|name| known.contains(name));
    let record = |sandbox: &Sandbox| Member {
        name: sandbox.name.clone().unwrap_or_else(|| sandbox.id.clone()),
        id: Some(sandbox.id.clone()),
        create_key: sandbox.id.clone(),
        commands: runs::past(pool.paths, &sandbox.id, |entry| entry.ran_on(&sandbox.id)).map_or(0, |runs| runs.len()),
        environment: Some(sandbox.environment.clone()),
        created_at: sandbox.created_at.map_or(now, system::milliseconds),
        auto_stop: sandbox.auto_stop_at.map(system::milliseconds).map(|at_ms| AutoStop { at_ms, ttl_seconds: at_ms.saturating_sub(now) / 1000 }),
        ..Member::default()
    };
    let unrecorded = listed.values().filter(|sandbox| !is_known(sandbox)).filter_map(|sandbox| {
        let is_pool = sandbox.labels.get(LABEL_ROLE).is_some_and(|role| role == Role::Pool.into_str());
        match sandbox.state {
            SandboxState::Starting | SandboxState::Running if is_pool => Some(Either::Left(record(sandbox))),
            SandboxState::Running | SandboxState::Stopped | SandboxState::Error => Some(Either::Right((record(sandbox), Removal::Unrecorded))),
            SandboxState::Starting | SandboxState::Stopping | SandboxState::Gone => None,
        }
    });
    let (adopted, mut discarded): (Vec<Member>, Vec<(Member, Removal)>) = unrecorded.partition_map(core::convert::identity);
    state.members.extend(discarded.iter_mut().map(|(orphan, _)| {
        orphan.bringing_up = Some(BringingUp::new(Step::Deleting, now));
        orphan.clone()
    }));
    discarded.extend(state.members.iter_mut().filter(|member| !member.busy()).filter_map(|member| {
        let reason = match found(member)?.state {
            SandboxState::Stopped | SandboxState::Error => Removal::Stopped,
            SandboxState::Running if member.role == Role::Builder => Removal::Builder,
            SandboxState::Running if member.broken.is_some() => Removal::Broken,
            _ => return None,
        };
        member.bringing_up = Some(BringingUp::new(Step::Deleting, now));
        Some((member.clone(), reason))
    }));
    state.members.extend(adopted);
    discarded
}

pub(crate) fn replenish(pool: &Pool<'_>, lock: File) -> Result<(), AppError> {
    let listed =
        wait::retry(|| pool.provider.list([(LABEL_PROJECT, pool.project.name.as_str())])).inspect_err(|error| output::note(format_args!("cannot list the sandboxes, so none is swept: {error}")));
    let by_id = listed.iter().flatten().map(|sandbox| (sandbox.id.as_str(), sandbox)).collect();
    let (spent, Plan { launch, renew, discard, ttl }) = pool.store.update(|state| {
        let now = system::now_ms();
        let spent = listed.is_ok().then(|| swept(pool, state, &by_id, now)).unwrap_or_default();
        (spent, plan(state, &pool.project, &by_id, now))
    })?;
    drop(lock);
    let runtime = Handle::current();
    thread::scope(|scope| {
        launch.iter().for_each(|member| {
            scope.spawn(|| {
                let _entered = runtime.enter();
                start(pool, member).unwrap_or_else(|error| output::note(format_args!("{}: {error}", member.name)));
            });
        });
        renew.iter().for_each(|id| {
            drop(wait::retry(|| lease::set_ttl(&pool.provider, &pool.store, id, ttl)).inspect_err(|error| output::note(format_args!("could not update the stop time of {id}: {error}"))));
        });
        spent.into_iter().chain(discard).for_each(|(member, reason)| {
            let discarded = || {
                pool.ask_deletion(member.id.as_deref().ok_or(PoolError::NoLease)?)?;
                pool.removed(&member, reason)
            };
            discarded().unwrap_or_else(|error| output::note(format_args!("could not delete {}: {error}", member.name)));
        });
    });
    Ok(())
}

fn start(pool: &Pool<'_>, member: &Member) -> Result<(), AppError> {
    let (started, at, began) = (SystemTime::now(), system::now_ms(), Instant::now());
    let brought = match provision::provision(pool, member) {
        Ok(None) => return Ok(()),
        result => result,
    };
    let error = brought.as_ref().err().map(ToString::to_string);
    let spent = matches!(brought, Err(PoolError::StartsSpent { .. }));
    let (held, reason, day) = pool.store.try_update(|state| {
        let now = system::now_ms();
        let environment = pool.project.config.sandbox.environment.as_deref();
        let reason = match &brought {
            Err(_) => Some(Removal::StartFailed),
            Ok(_) if state.waiting(environment, now) <= state.pool().filter(|member| member.is_ready_spare(now) && member.serves(environment)).count() => Some(Removal::Unneeded),
            Ok(_) => None,
        };
        error.as_ref().filter(|_| !spent).into_iter().for_each(|message| state.refusal = Some(Refusal { at: now, message: message.clone() }));
        let held = state.find_mut(&member.create_key).ok_or(PoolError::NoLease)?;
        held.bringing_up = reason.map(|_| BringingUp::new(Step::Deleting, now));
        Ok::<_, PoolError>((held.clone(), reason, state.limits_cache.as_ref().and_then(|limits| limits.day)))
    })?;
    let supplied = Supplied::of(at, &pool.project.name, &held, began.elapsed(), error, day);
    let appended = runs::append(pool.paths, &supplied);
    telemetry::emit_supply(&supplied, started);
    reason.map(|reason| pool.discard(&held, reason)).transpose()?;
    appended?;
    match brought {
        Ok(_) | Err(PoolError::StartsSpent { .. }) => Ok(()),
        Err(failed) => Err(failed.into()),
    }
}
