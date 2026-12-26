use core::ops::ControlFlow::{Break, Continue};
use core::time::Duration;
use std::thread;

use backon::{BlockingRetryable as _, ExponentialBuilder};
use rasm_boat::{BusyReason, CreateSandbox, ErrorKind, Provider, ProviderError, Sandbox, SandboxState};
use rasm_ssh::Target;
use tokio::time::Instant;
use uuid::Uuid;

use super::{LABEL_PROJECT, LABEL_ROLE, Pool, PoolError, START_LIMIT, lease, millis, stale_start, starts, supply, wait};
use crate::base::BaseRecord;
use crate::paths::Paths;
use crate::state::{BasePin, Creation, Member, Role, Start, StateError, Step};
use crate::transport::{self, TransferError, text};
use crate::{output, system};

// --- [VALUES] --------------------------------------------------------------------------

pub(crate) const BUILDER_ENVIRONMENT: &str = "bp-builder";

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub(crate) struct Provisioned {
    pub(crate) member: Member,
    pub(crate) sandbox: Sandbox,
    pub(crate) target: Target,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn provision(pool: &Pool<'_>, found: &Member) -> Result<Option<Provisioned>, PoolError> {
    let (at, began) = (system::now_ms(), Instant::now());
    pool.at(found, Step::Admitting)?;
    let demand = |id: &str| {
        let current = (found.role == Role::Pool).then(|| pool.store.load()).transpose()?;
        Ok::<_, StateError>(current.is_none_or(|state| {
            let now = system::now_ms();
            match state.find(id).and_then(Member::claimed).map(|claim| claim.step) {
                Some(Step::Starting) => supply::awaited(&state, &pool.project, now),
                Some(Step::Connecting) => supply::deficit(&state, &pool.project, now) > 0,
                Some(Step::Admitting | Step::Checking | Step::Preparing | Step::Deleting) | None => false,
            }
        }))
    };
    let refresh = |id: &str| {
        thread::sleep(wait::poll_interval());
        let latest = wait::retry(|| requested(demand(id), || pool.provider.get(id)))??;
        Ok::<_, PoolError>(latest.map_or(Break(None), Continue))
    };
    let reserve = || {
        let claim = pool.store.update(|state| {
            let now = system::now_ms();
            let awaited = supply::awaited(state, &pool.project, now);
            let held = state.claim_mut(&found.create_key)?.bringing_up.as_mut()?;
            (awaited && held.step == Step::Starting).then(|| (held.step, held.since) = (Step::Connecting, now))
        })?;
        Ok::<_, StateError>(claim.is_some())
    };
    let arrived = |(created, paid)| {
        let running = wait::settle(created, &mut |sandbox: Sandbox| match sandbox.state {
            SandboxState::Running => Ok(Break(Some(sandbox))),
            SandboxState::Starting if began.elapsed() >= START_LIMIT || stale_start(&sandbox, system::now_ms()) => Err(PoolError::StartTimeout { id: sandbox.id, waited: wait::seconds(START_LIMIT) }),
            SandboxState::Starting => refresh(&sandbox.id),
            SandboxState::Error => Err(PoolError::MemberFailed { name: found.name.clone(), id: sandbox.id, message: sandbox.error }),
            SandboxState::Stopping | SandboxState::Stopped | SandboxState::Gone => Err(PoolError::Disappeared { id: sandbox.id }),
        })?;
        Ok::<_, PoolError>(match running {
            Some(sandbox) if found.role == Role::Builder || reserve()? => Some((sandbox, paid)),
            Some(_) | None => None,
        })
    };
    let arrival = create(pool, found)?.map(arrived).transpose()?.flatten();
    let establish = |(sandbox, paid): (Sandbox, bool)| {
        let running = Instant::now();
        sandbox.is_degraded().then(|| output::note(format_args!("{}: {}. Using direct SSH", found.name, sandbox.condition())));
        let target = transport::sandbox(pool.paths, &sandbox.id);
        let connected = configure(pool.paths, &pool.provider, &sandbox.id, target, || demand(&sandbox.id))?;
        Ok::<_, PoolError>(connected.map(|host| (sandbox, paid, running, host)))
    };
    arrival
        .map(establish)
        .transpose()?
        .flatten()
        .map(|(sandbox, paid, running, target)| {
            let speed = thread_speed(&target);
            let start = Start { at, paid, starting_ms: millis(running.duration_since(began)), connecting_ms: millis(running.elapsed()), preparing_ms: 0 };
            let member = pool
                .store
                .member(&sandbox.id, |held| {
                    (held.thread_mib_per_second, held.start) = (speed, Some(start));
                    held.environment = Some(sandbox.environment.clone());
                    held.clone()
                })?
                .ok_or(PoolError::NoLease)?;
            Ok(Provisioned { member, sandbox, target })
        })
        .transpose()
}

fn requested<T, E>(demand: Result<bool, StateError>, call: impl FnOnce() -> Result<T, E>) -> Result<Result<Option<T>, StateError>, E> {
    match demand {
        Ok(active) => active.then(call).transpose().map(Ok),
        Err(error) => Ok(Err(error)),
    }
}

fn create(pool: &Pool<'_>, member: &Member) -> Result<Option<(Sandbox, bool)>, PoolError> {
    const LABEL_NO_ENVIRONMENT: &str = "boatparty.no-env";
    const LABEL_BASE: &str = "boatparty.base";
    const NO_BASE: &str = "blank";
    const BUILDER_TTL_SECONDS: u64 = Duration::from_hours(1).as_secs();
    let builder = member.role == Role::Builder;
    let project = &pool.project;
    let base = (!builder)
        .then(|| {
            let name = project.base_name();
            wait::retry(|| pool.provider.saved_snapshot(&name))
        })
        .transpose()?
        .flatten()
        .filter(|saved| saved.artifact.is_some());
    let record = match &base {
        Some(saved) => BaseRecord::of(pool.store.load()?.base, &pool.provider, saved)?,
        None => None,
    };
    let artifact = base.as_ref().and_then(|saved| saved.artifact.as_deref());
    let from = base.as_ref().map(|saved| saved.name.as_str());
    let size = project.settings.machine;
    output::note(format_args!("creating {} ({size} machine) from {}", member.name, from.unwrap_or("a blank disk")));
    let stated = project.config.sandbox.environment.as_deref();
    let (environment, ttl_seconds) = match member.role {
        Role::Builder => (stated.map(|_| BUILDER_ENVIRONMENT), Some(BUILDER_TTL_SECONDS)),
        Role::Pool => (stated, project.settings.idle_seconds()),
    };
    let labels = [
        Some((LABEL_PROJECT, project.name.as_str())),
        Some((LABEL_ROLE, member.role.into_str())),
        (!builder).then_some((LABEL_BASE, artifact.unwrap_or(NO_BASE))),
        environment.is_none().then_some((LABEL_NO_ENVIRONMENT, "true")),
    ];
    let request = CreateSandbox {
        name: Some(&member.name),
        size,
        ttl_seconds,
        labels: labels.into_iter().flatten().collect(),
        environment: environment.into(),
        from,
        snapshots: builder,
        fail_fast: true,
        ..CreateSandbox::default()
    };
    let initial = match &member.create_key {
        Creation::Request(key) => Ok(*key),
        Creation::Existing(_) => Err(PoolError::NoLease),
    }?;
    let send = |key: &Uuid| {
        let admitted = pool.store.load().map(|state| builder || supply::needed(&state, project, member, system::now_ms()));
        requested(admitted, || pool.provider.create(&request, Some(&key.to_string())))
    };
    let retry = |key, error: &ProviderError| {
        let kind = error.kind();
        let busy = *kind == ErrorKind::Busy { reason: BusyReason::IdempotencyInProgress };
        (*kind == ErrorKind::AtCapacity).then(Uuid::new_v4).or_else(|| (busy || wait::transient(kind)).then_some(key)).map(|next| (next, error.retry_after()))
    };
    let (created, paid) = starts::start(&pool.store, &pool.provider, || wait::retry_with(Duration::from_mins(3), initial, send, retry))?;
    created?
        .map(|sandbox| {
            let now = system::now_ms();
            pool.store.try_update(|state| {
                let held = state.claim_mut(&member.create_key).ok_or(PoolError::NoLease)?;
                held.id = Some(sandbox.id.clone());
                held.auto_stop = ttl_seconds.map(|ttl| lease::stop_time(&sandbox, ttl, now));
                held.recovery.base_pin = Some(artifact.map_or(BasePin::Blank, |id| BasePin::Named(id.to_owned())));
                held.sync = record.as_ref().map_or_default(|saved| saved.sync.clone());
                held.bringing_up.iter_mut().for_each(|claim| (claim.step, claim.since) = (Step::Starting, now));
                _ = artifact.map(|id| (state.base_chosen, state.base) = (Some(id.to_owned()), record));
                Ok((sandbox, paid))
            })
        })
        .transpose()
}

fn thread_speed(target: &Target) -> Option<u32> {
    const PROBE_MIB: u32 = 32;
    const PROBE_PASSES: u32 = 5;
    let probe = format!("python3 -c 'import hashlib,timeit;d=bytes({PROBE_MIB}<<20);print(round({PROBE_MIB}/min(timeit.repeat(lambda:hashlib.sha256(d).digest(),number=1,repeat={PROBE_PASSES}))))'");
    let measured = transport::run_quiet(target, &probe).map(|output| text(&output.stdout).parse());
    match measured {
        Ok(Ok(speed)) => Some(speed),
        Ok(Err(error)) => {
            output::note(format_args!("cannot read thread speed: {error}"));
            None
        }
        Err(error) => {
            output::note(format_args!("cannot measure thread speed: {error}"));
            None
        }
    }
}

pub(crate) fn connect(paths: &Paths, provider: &Provider, id: &str, force: bool) -> Result<Target, PoolError> {
    let target = transport::sandbox(paths, id);
    match target {
        ready if !force && ready.reachable() => Ok(ready),
        pending => configure(paths, provider, id, pending, || Ok(true))?.ok_or(PoolError::NoLease),
    }
}

fn configure(paths: &Paths, provider: &Provider, id: &str, target: Target, demand: impl Fn() -> Result<bool, StateError>) -> Result<Option<Target>, PoolError> {
    const SSH_KEY_LIMIT: Duration = Duration::from_mins(3);
    const CONNECT_RETRIES: usize = 5;
    let public_key = transport::ensure_key(paths)?;
    let authorizing = |kind: &ErrorKind| {
        wait::transient(kind) || *kind == ErrorKind::NotRunning || [BusyReason::Preparing, BusyReason::Starting, BusyReason::Resuming].into_iter().any(|reason| *kind == ErrorKind::Busy { reason })
    };
    let access = wait::retry_for(SSH_KEY_LIMIT, authorizing, || requested(demand(), || provider.authorize_ssh_key(id, &public_key)))??;
    let prepare = || {
        let output = transport::run_quiet(&target, &format!("mkdir -p {}", crate::runner::REMOTE_STATE_DIR))?;
        match output.status.code() {
            Some(255) | None => Err(TransferError::Ssh { step: "initializing the runner directory".to_owned(), status: output.status, stderr: text(&output.stderr) }),
            Some(_) => Ok(output),
        }
    };
    let open = |credentials| {
        _ = target.close_master();
        transport::configure(paths, &target, &credentials)?;
        let interval = wait::poll_interval();
        (|| requested(demand(), prepare))
            .retry(ExponentialBuilder::new().with_min_delay(interval).with_max_delay(interval.saturating_mul(5)).with_max_times(CONNECT_RETRIES))
            .notify(|_, _| output::note(format_args!("SSH to {id} is not ready yet; retrying")))
            .call()
            .map_err(|source| PoolError::SshUnreachable { id: id.to_owned(), source, condition: provider.get(id).map(|sandbox| sandbox.condition().to_string()) })?
            .map_err(PoolError::from)
    };
    match access.map(open).transpose()?.flatten() {
        Some(output) if output.status.success() => Ok(Some(target)),
        Some(output) => Err(PoolError::Ssh { id: id.to_owned(), message: text(&output.stderr) }),
        None => Ok(None),
    }
}
