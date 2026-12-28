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
use crate::runs::{self, Removal, Supplied, Timing};
use crate::state::{AutoStop, BringingUp, Creation, Member, ProjectState, Refusal, Request, Requirements, Role, StateError, Step, Store};
use crate::{output, system, telemetry};

// --- [TYPES] ---------------------------------------------------------------------------

struct Plan {
    launch: usize,
    renew: Vec<String>,
    discard: Vec<String>,
    ttl: Option<u64>,
}

#[derive(Clone, Copy)]
enum Slot {
    Idle { free: bool, fits: bool },
    Incoming(Step),
    Occupied,
}

impl Slot {
    const fn ready(self) -> bool {
        match self {
            Self::Idle { free, fits } => free && fits,
            Self::Incoming(_) | Self::Occupied => false,
        }
    }

    const fn arrival(self) -> Option<Step> {
        match self {
            Self::Incoming(step) => Some(step),
            Self::Idle { .. } | Self::Occupied => None,
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn inventory<'state>(state: &'state ProjectState, requirements: &Requirements, now: u64, observed_running: impl Fn(&Member) -> bool) -> impl Iterator<Item = (&'state Member, Slot)> {
    state.pool().filter_map(move |member| {
        let claim = member.claimed();
        let leased = member.live_leases().next().is_some();
        let deleting = member.deleting();
        (claim.is_some() || leased || deleting && member.id.is_some() || member.running(now) || observed_running(member)).then(|| {
            let slot = match claim {
                _ if leased || member.broken.is_some() || deleting => Slot::Occupied,
                Some(claim) if member.serves(requirements) && member.is_unowned() => Slot::Incoming(claim.step),
                Some(_) => Slot::Occupied,
                None => Slot::Idle { free: member.is_unowned(), fits: member.serves(requirements) },
            };
            (member, slot)
        })
    })
}

pub(super) fn available(state: &ProjectState, requirements: &Requirements, now: u64) -> usize {
    inventory(state, requirements, now, |_| false).filter(|(_, slot)| slot.ready() || slot.arrival().is_some()).count()
}

pub(super) fn needed(state: &ProjectState, requirements: &Requirements, member: &Member, now: u64) -> bool {
    let live = inventory(state, requirements, now, |_| false).collect_vec();
    let ready = live.iter().filter(|(_, slot)| slot.ready()).count();
    let missing = state.waiting(requirements, now).saturating_sub(ready);
    let incoming = live.iter().filter_map(|&(candidate, slot)| slot.arrival().map(|phase| (candidate, phase)));
    let step = incoming.clone().find_map(|(candidate, step)| {
        let same_claim = candidate.bringing_up.as_ref().zip(member.bringing_up.as_ref()).is_some_and(|(current, original)| current.same_generation(original));
        (candidate.create_key == member.create_key && same_claim).then_some(step)
    });
    match step {
        Some(Step::Checking) => {
            let arrived = incoming.clone().filter(|(candidate, _)| candidate.id.is_some()).count();
            !state.has_no_start(now) && incoming.filter(|(candidate, _)| candidate.id.is_none()).take(missing.saturating_sub(arrived)).any(|(candidate, _)| candidate.create_key == member.create_key)
        }
        Some(Step::Starting) => missing > incoming.filter(|(_, current)| *current == Step::Connecting).count(),
        Some(Step::Connecting) => missing > 0,
        Some(Step::Deleting) | None => false,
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
    state.members.iter().any(|member| member.deletion().is_some() && !member.busy()) || {
        let plan = plan(state, pool, None, now);
        plan.launch > 0 || !plan.renew.is_empty() || !plan.discard.is_empty()
    }
}

fn plan(state: &ProjectState, pool: &Pool<'_>, listed: Option<&BTreeMap<&str, &Sandbox>>, now: u64) -> Plan {
    let Pool { project, requirements, .. } = pool;
    let resume = state.starts_free_at.unwrap_or_default().max(now);
    let limited = resume > now;
    let ttl = project.settings.idle_seconds().map(|idle| idle + (resume - now).div_ceil(1000));
    let observed_running = |member: &Member| member.id.as_deref().and_then(|id| listed?.get(id)).is_some_and(|sandbox| sandbox.owned() && sandbox.state == SandboxState::Running);
    let can_discard = |member: &Member| listed.is_none() || observed_running(member);
    let live = inventory(state, requirements, now, observed_running).collect_vec();
    let requests = state.live_requests().collect_vec();
    let waiting = state.uncovered(requirements, now, requests.iter().copied());
    let refusal = state.refusal_for(requirements);
    let admitted = |request: &&Request| !limited && refusal.is_none_or(|refusal| request.at > refusal.at);
    let requesting = state.uncovered(requirements, now, requests.iter().copied().filter(admitted));
    let ready = live.iter().filter(|(_, slot)| slot.ready()).count().min(waiting);
    let incoming = live.iter().filter(|(_, slot)| slot.arrival().is_some()).count();
    let missing = requesting.saturating_sub(incoming + ready);
    let headroom = (project.settings.max_sandboxes as usize).saturating_sub(live.len());
    let launch = missing.min(headroom);
    let owners = active(state, project, now);
    let belongs_to_active_checkout = |member: &Member| member.commands > 0 && member.last_workspace.as_deref().is_some_and(|owner| owners.contains(owner));
    let elsewhere = |member: &Member| requests.iter().any(|request| &request.requirements != requirements && member.serves(&request.requirements));
    let (retained, candidates): (Vec<_>, Vec<_>) = live
        .into_iter()
        .filter_map(|(member, slot)| match slot {
            Slot::Idle { free: true, fits } if !elsewhere(member) => Some(Either::Right((member, fits, belongs_to_active_checkout(member)))),
            Slot::Idle { free, fits } => Some(Either::Left((member, free, fits))),
            Slot::Incoming(_) | Slot::Occupied => None,
        })
        .partition_map(core::convert::identity);
    let ranked = candidates.into_iter().sorted_by_cached_key(|&(member, fits, useful)| Reverse((fits, useful, member.last_used_at))).collect_vec();
    let required = ready.saturating_sub(retained.iter().filter(|(_, free, fits)| *free && *fits).count());
    let spare = ranked[required..].iter().enumerate().take_while(|&(index, &(_, fits, useful))| limited || index < project.settings.spares as usize && fits && useful).count();
    let (kept, surplus) = ranked.split_at(required + spare);
    let surplus = surplus.iter().filter(|(member, ..)| can_discard(member)).filter_map(|(member, ..)| member.id.clone()).collect_vec();
    let replacements = missing.saturating_sub(headroom + surplus.len());
    let obsolete = |member: &Member| {
        let mut owned = requests.iter().copied().filter(|request| request.workspace.as_deref() == member.affinity.as_deref());
        can_discard(member) && owned.clone().filter(admitted).any(|request| &request.requirements == requirements) && !owned.any(|request| member.serves(&request.requirements))
    };
    let retiring: BTreeSet<_> = retained.iter().filter(|(member, free, fits)| !free && !fits && obsolete(member)).filter_map(|(member, ..)| member.id.as_deref()).take(replacements).collect();
    let renew = iter::chain(retained.iter().map(|(member, ..)| *member), kept.iter().map(|(member, ..)| *member))
        .filter_map(|member| {
            let id = member.id.as_ref()?;
            let due = match (member.auto_stop, project.settings.idle_ms()) {
                (Some(stop), Some(idle)) => stop.at_ms <= resume || !limited && stop.at_ms.saturating_sub(now) > idle,
                (None, None) => false,
                (Some(_), None) | (None, Some(_)) => true,
            };
            (due && !retiring.contains(id.as_str())).then(|| id.clone())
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

fn swept(pool: &Pool<'_>, state: &mut ProjectState, listed: Option<&BTreeMap<&str, &Sandbox>>, listed_at: u64, now: u64) -> Vec<(Member, Removal)> {
    let recent = |member: &Member| {
        let connected = member.start.as_ref().map_or(0, |start| start.at.saturating_add(start.starting_ms).saturating_add(start.connecting_ms));
        listed_at.saturating_sub(member.created_at.max(member.last_used_at).max(connected)) <= millis(Duration::from_mins(2))
    };
    let found = |id: &str| listed?.get(id).copied();
    let deleting = || BringingUp::new(Step::Deleting, now);
    state.members.retain(|member| listed.is_none() || member.deletion().is_some() || member.id.as_deref().is_some_and(|id| found(id).map_or_else(|| recent(member), Sandbox::owned)) || member.busy());
    let (known, reserved_names): (BTreeSet<_>, BTreeSet<_>) = state.members.iter().partition_map(|member| match &member.id {
        Some(id) => Either::Left(id.as_str()),
        None => Either::Right(member.name.as_str()),
    });
    let is_known = |sandbox: &Sandbox| known.contains(sandbox.id.as_str()) || sandbox.name.as_deref().is_some_and(|name| reserved_names.contains(name));
    let candidates = listed.into_iter().flat_map(BTreeMap::values).copied().filter(|sandbox| sandbox.owned() && !is_known(sandbox)).collect_vec();
    let mut history = runs::sandbox_usage(pool.paths, &pool.project.name, candidates.iter().copied().map(|sandbox| sandbox.id.as_str()))
        .inspect_err(|error| output::note(format_args!("could not recover run history for {}: {error}", pool.project.name)))
        .unwrap_or_default();
    let recovered = candidates.into_iter().filter_map(|sandbox| {
        let runs::SandboxUsage { commands, last_workspace } = history.remove(sandbox.id.as_str())?;
        let is_pool = sandbox.labels.get(LABEL_ROLE).is_some_and(|role| role == Role::Pool.into_str());
        let reason = match sandbox.state {
            SandboxState::Starting if stale_start(sandbox, now) => Some(Some(Removal::StartFailed)),
            SandboxState::Starting | SandboxState::Running if is_pool => Some(None),
            SandboxState::Running | SandboxState::Stopped | SandboxState::Error => Some(Some(Removal::Unrecorded)),
            SandboxState::Starting | SandboxState::Stopping | SandboxState::Cancelled => None,
        }?;
        let member = Member {
            environment: Some(ObservedEnvironment::from(sandbox)),
            size: sandbox.size,
            id: Some(sandbox.id.clone()),
            create_key: Creation::Existing(sandbox.id.clone()),
            name: sandbox.name.clone().unwrap_or_else(|| sandbox.id.clone()),
            last_workspace,
            bringing_up: reason.map(|_| deleting()),
            created_at: sandbox.created_at.map_or(now, system::milliseconds),
            commands,
            auto_stop: sandbox.auto_stop_at.map(AutoStop::observed),
            ..Member::default()
        };
        Some(match reason {
            Some(reason) => Either::Right((member, reason)),
            None => Either::Left(member),
        })
    });
    let (adopted, mut discarded): (Vec<_>, Vec<_>) = recovered.partition_map(core::convert::identity);
    let recovered_count = discarded.len();
    discarded.extend(state.members.iter_mut().filter(|member| !member.busy()).filter_map(|member| {
        let reason = member.deletion().map(|pending| pending.reason).or_else(|| {
            let sandbox = found(member.id.as_deref()?).filter(|sandbox| sandbox.owned())?;
            member.size = sandbox.size.or(member.size);
            member.environment.get_or_insert_with(|| ObservedEnvironment::from(sandbox));
            match sandbox.state {
                SandboxState::Starting if stale_start(sandbox, now) => Some(Removal::StartFailed),
                SandboxState::Stopped | SandboxState::Error | SandboxState::Cancelled => Some(Removal::Stopped),
                SandboxState::Running if member.role == Role::Builder => Some(Removal::Builder),
                SandboxState::Running | SandboxState::Starting | SandboxState::Stopping if member.deleting() => Some(Removal::Unneeded),
                SandboxState::Running => member.broken.is_some().then_some(Removal::Broken),
                SandboxState::Starting | SandboxState::Stopping => None,
            }
        })?;
        member.begin_deletion(now);
        Some((member.clone(), reason))
    }));
    state.members.extend(discarded[..recovered_count].iter().map(|(member, _)| member.clone()));
    state.members.extend(adopted);
    discarded
}

pub(crate) fn replenish(pool: &Pool<'_>, lock: File) -> Result<(), AppError> {
    let listed_at = system::now_ms();
    let listed = wait::retry(|| pool.provider.sandboxes([(LABEL_PROJECT, pool.project.name.as_str())], None).collect::<Result<Vec<_>, _>>());
    let by_id = listed.iter().flatten().map(|sandbox| (sandbox.id.as_str(), sandbox)).collect();
    let observed = match &listed {
        Ok(_) => Some(&by_id),
        Err(error) => {
            output::note(format_args!("cannot list the sandboxes, skipping ordinary cleanup: {error}"));
            None
        }
    };
    let (launch, renew, discard, ttl) = pool.store.update(|state| {
        let now = system::now_ms();
        let spent = swept(pool, state, observed, listed_at, now);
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
                member.begin_deletion(now);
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
            None => (matches!(brought, Ok(None)) || !needed(state, &pool.requirements, member, now)).then_some(Removal::Unneeded),
        };
        let held = state.claim_mut(&member.create_key).ok_or(PoolError::NoLease)?;
        held.bringing_up = reason.map(|_| BringingUp::new(Step::Deleting, now));
        Ok::<_, PoolError>((held.clone(), reason, state.limits_cache.as_ref().and_then(|limits| limits.starts?.day)))
    })?;
    let timing = Timing { started, elapsed: began.elapsed() };
    let appended = (held.id.is_some() || error.is_some()).then(|| {
        let supplied = Supplied::of(timing, &pool.project.name, &held, error, day);
        let written = runs::append(pool.paths, &supplied);
        telemetry::emit_supply(&supplied);
        written
    });
    reason.map(|reason| pool.discard(&held, reason)).transpose()?;
    appended.transpose()?;
    match brought {
        Err(failed) if !spent => Err(failed),
        _ => Ok(()),
    }
}
