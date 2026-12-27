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
use crate::state::{AutoStop, BringingUp, Creation, Member, ProjectState, Refusal, Request, Requirements, Role, StateError, Step, Store};
use crate::{output, system, telemetry};

// --- [TYPES] ---------------------------------------------------------------------------

struct Plan {
    launch: usize,
    renew: Vec<String>,
    discard: Vec<String>,
    ttl: Option<u64>,
}

struct Capacity<'state> {
    idle: Vec<(&'state Member, bool)>,
    incoming: Vec<(&'state Member, Step)>,
    ready: usize,
    live: usize,
}

impl<'state> Capacity<'state> {
    fn scan(state: &'state ProjectState, requirements: &Requirements, running: impl Fn(&Member) -> bool) -> Self {
        let live = state
            .pool()
            .filter_map(|member| {
                let claim = member.claimed();
                let leased = member.live_leases().next().is_some();
                (claim.is_some() || leased || running(member)).then_some((member, claim, leased))
            })
            .collect_vec();
        let (idle, incoming): (Vec<_>, Vec<_>) = live
            .iter()
            .filter(|(member, _, leased)| !*leased && member.broken.is_none() && !member.deleting())
            .filter_map(|&(member, claim, _)| {
                let unowned = member.is_unowned();
                match claim {
                    Some(claim) => (unowned && member.serves(requirements)).then_some(Either::Right((member, claim.step))),
                    None => Some(Either::Left((member, unowned))),
                }
            })
            .partition_map(core::convert::identity);
        let ready = idle.iter().filter(|&&(member, unowned)| unowned && member.serves(requirements)).count();
        Self { idle, incoming, ready, live: live.len() }
    }

    fn current(state: &'state ProjectState, requirements: &Requirements, now: u64) -> Self { Self::scan(state, requirements, |member| member.running(now)) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn available(state: &ProjectState, requirements: &Requirements, now: u64) -> usize {
    let capacity = Capacity::current(state, requirements, now);
    capacity.ready + capacity.incoming.len()
}

pub(super) fn deficit(state: &ProjectState, requirements: &Requirements, now: u64) -> usize { state.waiting(requirements, now).saturating_sub(Capacity::current(state, requirements, now).ready) }

pub(super) fn awaited(state: &ProjectState, requirements: &Requirements, now: u64) -> bool {
    let capacity = Capacity::current(state, requirements, now);
    let connecting = capacity.incoming.iter().filter(|(_, step)| *step == Step::Connecting).count();
    state.waiting(requirements, now) > capacity.ready + connecting
}

pub(super) fn needed(state: &ProjectState, requirements: &Requirements, member: &Member, now: u64) -> bool {
    !state.has_no_start(now) && {
        let capacity = Capacity::current(state, requirements, now);
        let pending = capacity.incoming.iter().map(|(candidate, _)| *candidate);
        let arrived = pending.clone().filter(|candidate| candidate.id.is_some()).count();
        let slots = state.waiting(requirements, now).saturating_sub(capacity.ready + arrived);
        pending.filter(|candidate| candidate.id.is_none()).take(slots).any(|candidate| candidate.create_key == member.create_key)
    }
}

pub(crate) fn active<'state>(state: &'state ProjectState, project: &Definition, now: u64) -> BTreeSet<&'state str> {
    let recent = |at| project.settings.idle_ms().is_none_or(|idle| now.saturating_sub(at) < idle / 2);
    state
        .pool()
        .filter(|member| !member.is_unowned() && !member.deleting() && member.broken.is_none() && (member.busy() || member.running(now) && recent(member.last_used_at)))
        .filter_map(|member| member.affinity.as_deref())
        .collect()
}

pub(super) fn is_due(state: &ProjectState, pool: &Pool<'_>, now: u64) -> bool {
    let plan = plan(state, pool, None, now);
    plan.launch > 0 || !plan.renew.is_empty() || !plan.discard.is_empty()
}

fn plan(state: &ProjectState, pool: &Pool<'_>, listed: Option<&BTreeMap<&str, &Sandbox>>, now: u64) -> Plan {
    let Pool { project, requirements, .. } = pool;
    let limited = state.has_no_start(now);
    let ttl = lease::idle_ttl(&project.settings, limited);
    let observed_running = |member: &Member| member.id.as_deref().and_then(|id| listed?.get(id)).is_some_and(|sandbox| sandbox.owned() && sandbox.state == SandboxState::Running);
    let can_discard = |member: &Member| listed.is_none() || observed_running(member);
    let capacity = Capacity::scan(state, requirements, |member| member.running(now) || observed_running(member));
    let requests = state.live_requests().collect_vec();
    let waiting = state.uncovered(requirements, now, requests.iter().copied());
    let refusal = state.refusal_for(requirements);
    let admitted = |request: &&Request| !limited && refusal.is_none_or(|refusal| request.at > refusal.at);
    let requesting = state.uncovered(requirements, now, requests.iter().copied().filter(admitted));
    let ready = capacity.ready.min(waiting);
    let missing = requesting.saturating_sub(capacity.incoming.len() + ready);
    let headroom = (project.settings.max_sandboxes as usize).saturating_sub(capacity.live);
    let launch = missing.min(headroom);
    let owners = active(state, project, now);
    let useful = |member: &Member| member.commands > 0 && member.last_workspace.as_deref().is_some_and(|owner| owners.contains(owner));
    let serves = |member: &Member| member.serves(requirements);
    let elsewhere = |member: &Member| requests.iter().any(|request| &request.requirements != requirements && member.serves(&request.requirements));
    let (retained, candidates): (Vec<_>, Vec<_>) = capacity.idle.into_iter().partition(|&(member, unowned)| !unowned || (!serves(member) && elsewhere(member)));
    let candidates = candidates.into_iter().map(|(member, _)| member);
    let ranked = candidates.sorted_by_cached_key(|member| Reverse((serves(member), useful(member), member.last_used_at))).collect_vec();
    let spare = ranked[ready..].iter().enumerate().take_while(|&(index, member)| limited || index < project.settings.spares as usize && serves(member) && useful(member)).count();
    let (kept, surplus) = ranked.split_at(ready + spare);
    let surplus = surplus.iter().filter(|member| can_discard(member)).filter_map(|member| member.id.clone()).collect_vec();
    let replacements = missing.saturating_sub(headroom + surplus.len());
    let obsolete = |member: &Member| {
        let mut owned = requests.iter().copied().filter(|request| request.workspace.as_deref() == member.affinity.as_deref());
        !serves(member) && can_discard(member) && owned.clone().filter(admitted).any(|request| &request.requirements == requirements) && !owned.any(|request| member.serves(&request.requirements))
    };
    let retiring: BTreeSet<_> = retained.iter().filter(|(member, unowned)| !unowned && obsolete(member)).filter_map(|(member, _)| member.id.as_deref()).take(replacements).collect();
    let renew = iter::chain(retained.iter().map(|(member, _)| *member), kept.iter().copied())
        .filter_map(|member| {
            let id = member.id.as_ref()?;
            (!retiring.contains(id.as_str()) && (member.auto_stop.is_some() != ttl.is_some() || !member.running(now))).then(|| id.clone())
        })
        .collect();
    let discard = iter::chain(surplus, retiring.into_iter().map(str::to_owned)).collect();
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
    state
        .members
        .retain(|member| member.busy() || member.id.is_some() && found(member).map_or_else(|| now.saturating_sub(member.created_at) <= millis(Duration::from_mins(2)), |sandbox| sandbox.owned()));
    let (known, pending): (BTreeSet<_>, BTreeSet<_>) = state.members.iter().partition_map(|member| match &member.id {
        Some(id) => Either::Left(id.as_str()),
        None => Either::Right(member.name.as_str()),
    });
    let is_known = |sandbox: &Sandbox| known.contains(sandbox.id.as_str()) || sandbox.name.as_deref().is_some_and(|name| pending.contains(name));
    let candidates = listed.values().copied().filter(|sandbox| sandbox.owned() && !is_known(sandbox)).collect_vec();
    let history = (!candidates.is_empty())
        .then(|| runs::past(pool.paths, &pool.project.name, |entry| candidates.iter().any(|sandbox| entry.ran_on(&sandbox.id) || entry.removed(&sandbox.id)).then_some(entry)))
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
            size: sandbox.size,
            id: Some(sandbox.id.clone()),
            create_key: Creation::Existing(sandbox.id.clone()),
            name: sandbox.name.clone().unwrap_or_else(|| sandbox.id.clone()),
            last_workspace: ran.clone().find_map(|entry| entry.workspace.clone()),
            created_at: sandbox.created_at.map_or(now, system::milliseconds),
            commands: ran.count(),
            auto_stop: sandbox.auto_stop_at.map(AutoStop::observed),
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
        member.size = sandbox.size.or(member.size);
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
    let (launch, renew, discard, ttl) = pool.store.update(|state| {
        let now = system::now_ms();
        let spent = match &listed {
            Ok(_) => swept(pool, state, &by_id, now),
            Err(error) => {
                output::note(format_args!("cannot list the sandboxes, so none is swept: {error}"));
                Vec::new()
            }
        };
        let Plan { launch, renew, discard, ttl } = plan(state, pool, Some(&by_id), now);
        let launch = state
            .vacancies(&pool.project.name, launch)
            .into_iter()
            .map(|name| {
                let member = state.add(name, Role::Pool, now);
                member.bringing_up = Some(BringingUp { requirements: Some(pool.requirements.clone()), ..BringingUp::new(Step::Checking, now) });
                member.clone()
            })
            .collect_vec();
        let discard = iter::chain(
            spent,
            discard.into_iter().filter_map(|id| {
                let member = state.find_mut(&id)?;
                member.bringing_up = Some(BringingUp::new(Step::Deleting, now));
                Some((member.clone(), Removal::Unneeded))
            }),
        )
        .collect_vec();
        (launch, renew, discard, ttl)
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
        discard.into_iter().for_each(retire);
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
                (!spent).then(|| state.refusal = Some(Refusal { at: now, message: message.clone(), requirements: Some(pool.requirements.clone()) }));
                Some(Removal::StartFailed)
            }
            None => (matches!(brought, Ok(None)) || deficit(state, &pool.requirements, now) == 0).then_some(Removal::Unneeded),
        };
        let held = state.claim_mut(&member.create_key).ok_or(PoolError::NoLease)?;
        held.bringing_up = reason.map(|_| BringingUp::new(Step::Deleting, now));
        Ok::<_, PoolError>((held.clone(), reason, state.limits_cache.as_ref().and_then(|limits| limits.starts?.day)))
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
