use core::cmp::Reverse;
use core::convert::identity;
use core::time::Duration;
use std::collections::{BTreeMap, BTreeSet};
use std::fs::File;
use std::thread;
use std::time::{Instant, SystemTime};

use itertools::{Either, Itertools as _};
use jiff::Timestamp;
use rasm_boat::{Sandbox, SandboxState};
use tokio::runtime::Handle;

use super::{LABEL_PROJECT, LABEL_ROLE, Pool, PoolError, Provisioned, connect, lease, millis, provision, wait};
use crate::account::Settings;
use crate::errors::AppError;
use crate::runs::{self, Removal, StepRun, Supplied};
use crate::state::{AutoStop, BringingUp, Member, ProjectState, Refusal, Role, Start, StateError, Step, Store};
use crate::{output, system, telemetry};

// --- [VALUES] --------------------------------------------------------------------------

const MINUTE_MS: u64 = 60_000;
const LISTED_AFTER_MS: u64 = 2 * MINUTE_MS;
const REFUSED_MS: u64 = 5 * MINUTE_MS;

// --- [TYPES] ---------------------------------------------------------------------------

struct Plan {
    start: Vec<Member>,
    renew: Vec<String>,
    discard: Vec<Member>,
    ttl: Option<u64>,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const fn needs_ttl(member: &Member, wanted_ttl: Option<u64>) -> bool { member.auto_stop.is_some() != wanted_ttl.is_some() }

pub(super) fn is_due(pool: &ProjectState, environment: Option<&str>, settings: &Settings, now: u64) -> bool {
    let no_start = pool.has_no_start(now);
    let ttl = lease::idle_ttl(settings, no_start);
    pool.pool().any(|member| needs_ttl(member, ttl) && member.is_idle(now))
        || (!no_start && {
            let waiting = pool.waiting();
            let want = spares(pool, settings, now) + waiting;
            let (free, prepared) = pool
                .pool()
                .filter(|member| member.is_ready_spare(now))
                .fold((0, 0), |(free, prepared), member| (free + 1, prepared + usize::from(member.steps.is_some() && member.serves(environment))));
            let refused = pool.refusal.as_ref().is_some_and(|refusal| now.saturating_sub(refusal.at) < REFUSED_MS);
            free > want || (!refused && prepared < want && prepared < want.saturating_sub(arriving(pool, waiting > 0, now)))
        })
}

pub(super) fn arriving(pool: &ProjectState, waiting: bool, now: u64) -> usize {
    let starts = pool.pool().filter_map(|member| member.start.as_ref()).map(Start::duration).sorted().collect_vec();
    let start = starts.get(starts.len() / 2);
    pool.pool()
        .filter(|member| member.is_unowned())
        .map(|member| {
            let claimed = member.claimed().is_some_and(|claim| claim.step != Step::Deleting && !(waiting && claim.is_slow(now)));
            let lent = member.live_leases().any(|lease| start.is_none_or(|start| Duration::from_millis(now.saturating_sub(lease.started_at)) < *start));
            usize::from(claimed) + usize::from(lent)
        })
        .sum()
}

fn spares(pool: &ProjectState, settings: &Settings, now: u64) -> usize {
    let recent = |member: &Member| member.busy() || settings.idle_ms().is_none_or(|idle| now.saturating_sub(member.last_used_at) < idle / 2);
    let active = pool.pool().filter(|member| !member.is_unowned() && member.runs(now) && recent(member)).count();
    active.min(settings.spares as usize)
}

fn plan(pool: &mut ProjectState, project: &str, environment: Option<&str>, listed: &BTreeMap<&str, &Sandbox>, current: &BTreeSet<String>, settings: &Settings, now: u64) -> Plan {
    let (waiting, no_start) = (pool.waiting(), pool.has_no_start(now));
    let want = spares(pool, settings, now) + waiting;
    let target = want.saturating_sub(arriving(pool, waiting > 0, now));
    let ttl = lease::idle_ttl(settings, no_start);
    let running = |member: &Member| member.id.as_deref().and_then(|id| listed.get(id)).is_some_and(|sandbox| sandbox.state == SandboxState::Running);
    let fits = |member: &Member| member.is_idle(now) && (no_start || member.serves(environment)) && (waiting > 0 || member.steps.as_ref() == Some(current));
    let free = pool.pool().filter(|member| member.is_unowned() && !member.busy() && member.broken.is_none());
    let ranked = free
        .filter_map(|member| {
            let ready = fits(member);
            (ready || running(member)).then_some((member, ready))
        })
        .sorted_by_cached_key(|(member, ready)| Reverse((*ready, member.serves(environment), member.last_used_at)))
        .collect_vec();
    let (kept, surplus) = ranked.split_at(want.min(ranked.len()));
    let (ready, pending) = kept.split_at(kept.partition_point(|(_, ready)| *ready));
    let (reuse, pending) = pending.split_at(target.saturating_sub(ready.len()).min(pending.len()));
    let owned_idle = pool.pool().filter(|member| !member.is_unowned() && !member.busy() && member.broken.is_none() && running(member));
    let renew = ready.iter().chain(pending).map(|(member, _)| *member).chain(owned_idle).filter(|member| needs_ttl(member, ttl)).filter_map(|member| member.id.clone()).collect();
    let retained = ready.len() + reuse.len();
    let reuse = reuse.iter().map(|(member, _)| member.create_key.clone()).collect_vec();
    let surplus = surplus.iter().filter(|(member, _)| !no_start && running(member)).map(|(member, _)| member.create_key.clone()).collect_vec();
    let live = pool.pool().filter(|member| member.runs(now) || member.claimed().is_some_and(|claim| claim.step != Step::Deleting)).count();
    let headroom = (settings.max_sandboxes as usize).saturating_sub(live);
    let create = (retained..target).take(headroom).take_while(|_| !no_start).map(|_| pool.add(pool.next_member_name(project), Role::Pool, now)).collect_vec();
    let start = reuse.into_iter().chain(create).filter_map(|key| pool.claim(&key, Step::Checking, now)).collect();
    let discard = surplus.into_iter().filter_map(|key| pool.claim(&key, Step::Deleting, now)).collect();
    Plan { start, renew, discard, ttl }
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

fn swept(pool: &mut ProjectState, listed: &BTreeMap<&str, &Sandbox>, now: u64) -> Vec<(Member, Removal)> {
    let found = |member: &Member| member.id.as_deref().and_then(|id| listed.get(id));
    pool.members.retain(|member| member.busy() || found(member).is_some() || now.saturating_sub(member.created_at) <= LISTED_AFTER_MS);
    let known: BTreeSet<&str> = pool.members.iter().map(|member| member.id.as_deref().unwrap_or(&member.name)).collect();
    let is_known = |sandbox: &Sandbox| known.contains(sandbox.id.as_str()) || sandbox.name.as_deref().is_some_and(|name| known.contains(name));
    let milliseconds = |at: Timestamp| at.as_millisecond().max(0).unsigned_abs();
    let record = |sandbox: &Sandbox| Member {
        name: sandbox.name.clone().unwrap_or_else(|| sandbox.id.clone()),
        id: Some(sandbox.id.clone()),
        create_key: sandbox.id.clone(),
        environment: Some(sandbox.environment.clone()),
        created_at: sandbox.created_at.map_or(now, milliseconds),
        auto_stop: sandbox.auto_stop_at.as_deref().and_then(|at| at.parse().ok()).map(|at| AutoStop { at_ms: milliseconds(at), ttl_seconds: milliseconds(at).saturating_sub(now) / 1000 }),
        ..Member::default()
    };
    let unrecorded = listed.values().filter(|sandbox| !is_known(sandbox)).filter_map(|sandbox| {
        let is_pool = sandbox.labels.get(LABEL_ROLE).is_some_and(|role| role == Role::Pool.into_str());
        match sandbox.state {
            SandboxState::Starting | SandboxState::Running if is_pool => Some(Either::Left(record(sandbox))),
            SandboxState::Running | SandboxState::Stopped | SandboxState::Error => Some(Either::Right(record(sandbox))),
            SandboxState::Starting | SandboxState::Stopping | SandboxState::Gone => None,
        }
    });
    let (adopted, orphans): (Vec<_>, Vec<_>) = unrecorded.partition_map(identity);
    let spent_as = |member: &Member| match found(member).map(|sandbox| sandbox.state) {
        Some(SandboxState::Stopped | SandboxState::Error) => Some(Removal::Stopped),
        Some(SandboxState::Running) if member.role == Role::Builder => Some(Removal::Builder),
        Some(SandboxState::Running) => member.broken.as_ref().map(|_| Removal::Broken),
        Some(SandboxState::Starting | SandboxState::Stopping | SandboxState::Gone) | None => None,
    };
    let spent = pool.members.iter_mut().filter(|member| !member.busy()).filter_map(|member| {
        let reason = spent_as(member)?;
        member.bringing_up = Some(BringingUp { step: Step::Deleting, ..BringingUp::new(now) });
        Some((member.clone(), reason))
    });
    let discarded = orphans.into_iter().map(|orphan| (orphan, Removal::Unrecorded)).chain(spent.collect_vec()).collect();
    pool.members.extend(adopted);
    discarded
}

pub(crate) fn replenish(
    pool: &Pool<'_>,
    lock: File,
    current: &BTreeSet<String>,
    prepare: impl Fn(&Provisioned) -> Result<(Option<u8>, BTreeMap<String, StepRun>), AppError> + Sync,
) -> Result<(), AppError> {
    let starts = round(pool, current)?;
    drop(lock);
    let (runtime, prepare) = (Handle::current(), &prepare);
    thread::scope(|scope| {
        starts.iter().for_each(|member| {
            scope.spawn(|| {
                let _entered = runtime.enter();
                start(pool, member, current, prepare).unwrap_or_else(|error| output::note(format_args!("{}: {error}", member.name)));
            });
        });
    });
    Ok(())
}

fn round(pool: &Pool<'_>, current: &BTreeSet<String>) -> Result<Vec<Member>, AppError> {
    let sandboxes = wait::retry(|| pool.provider.list([(LABEL_PROJECT, pool.project.name.as_str())]));
    let is_listed = sandboxes.as_ref().inspect_err(|error| output::note(format_args!("cannot list the sandboxes, so none is swept: {error}"))).is_ok();
    let sandboxes = sandboxes.unwrap_or_default();
    let listed: BTreeMap<&str, &Sandbox> = sandboxes.iter().map(|sandbox| (sandbox.id.as_str(), sandbox)).collect();
    let (removed, Plan { start, renew, discard, ttl }) = pool.store.update(|state| {
        let now = system::now_ms();
        let removed = is_listed.then(|| swept(state, &listed, now)).unwrap_or_default();
        (removed, plan(state, &pool.project.name, pool.project.config.sandbox.environment.as_deref(), &listed, current, &pool.project.settings, now))
    })?;
    renew
        .iter()
        .try_for_each(|id| wait::retry(|| lease::set_ttl(&pool.provider, &pool.store, id, ttl)).map(drop))
        .unwrap_or_else(|error| output::note(format_args!("could not update the stop time of a free sandbox: {error}; the next round tries again")));
    let discarded = removed.into_iter().chain(discard.into_iter().map(|member| (member, Removal::Unneeded)));
    discarded
        .into_iter()
        .try_for_each(|(member, reason)| {
            pool.ask_deletion(member.id.as_deref().unwrap_or_default())?;
            pool.forget(&member)?;
            pool.removed(&member, reason)
        })
        .unwrap_or_else(|error| output::note(format_args!("could not delete a sandbox nothing needs: {error}; the next helper tries again")));
    Ok(start)
}

fn start(pool: &Pool<'_>, member: &Member, current: &BTreeSet<String>, prepare: impl Fn(&Provisioned) -> Result<(Option<u8>, BTreeMap<String, StepRun>), AppError>) -> Result<(), AppError> {
    let (started, at, began) = (SystemTime::now(), system::now_ms(), Instant::now());
    let brought = match &member.id {
        None => provision::provision(pool, member),
        Some(id) => {
            let no_start = pool.store.load()?.has_no_start(at);
            let wanted_ttl = lease::idle_ttl(&pool.project.settings, no_start);
            let kept = wait::retry(|| lease::set_ttl(&pool.provider, &pool.store, id, wanted_ttl)).and_then(|_| wait::retry(|| pool.provider.get(id)));
            kept.map_err(PoolError::from).and_then(|sandbox| connect(pool.paths, &pool.provider, id, false).map(|target| Provisioned { member: member.clone(), sandbox, target }))
        }
    };
    let is_awaited = pool.store.load()?.waiting() > 0;
    let is_discarded = brought.as_ref().is_err_and(|failed| member.id.is_none() || !matches!(failed, PoolError::Provider(unreached) if wait::transient(unreached.kind())));
    let preparing = Instant::now();
    let prepared = brought.as_ref().ok().filter(|_| !is_awaited && !is_discarded).map(|up| {
        pool.at(&up.member, Step::Preparing)?;
        prepare(up)
    });
    let prepared_in = prepared.as_ref().map_or(Duration::ZERO, |_| preparing.elapsed());
    let held = pool.modify(member, |held| {
        held.cpu_steal_percent = prepared.as_ref().and_then(|prepared| prepared.as_ref().ok()?.0).or(held.cpu_steal_percent);
        held.bringing_up = is_discarded.then(|| BringingUp { step: Step::Deleting, ..BringingUp::new(system::now_ms()) });
        held.steps = prepared.as_ref().map(|_| current.clone());
        held.start = held.start.take().map(|start| match start {
            start if start.at >= at => Start { preparing_ms: millis(prepared_in), ..start },
            previous => previous,
        });
    })?;
    let refused = brought.as_ref().err().filter(|failed| member.id.is_none() && !matches!(failed, PoolError::StartsSpent { .. }));
    refused.map_or(Ok(()), |failed| pool.store.update(|project| project.refusal = Some(Refusal { at: system::now_ms(), message: failed.to_string() })))?;
    let (steps, unprepared) = prepared.map_or_default(|prepared| prepared.map_or_else(|error| (BTreeMap::new(), Some(error.to_string())), |(_, steps)| (steps, None)));
    let error = brought.as_ref().err().map(ToString::to_string).or(unprepared);
    let day = pool.store.load()?.limits_cache.and_then(|limits| limits.day);
    let supplied = Supplied::of(at, &pool.project.name, &held, began.elapsed(), prepared_in, steps, error, day);
    runs::append(pool.paths, &supplied)?;
    telemetry::emit_supply(&supplied, started);
    is_discarded.then(|| pool.discard(&held, Removal::StartFailed)).transpose()?;
    match brought {
        Ok(_) | Err(PoolError::StartsSpent { .. }) => Ok(()),
        Err(failed) => Err(failed.into()),
    }
}
