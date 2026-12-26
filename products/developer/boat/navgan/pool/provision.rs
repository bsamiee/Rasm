use core::ops::ControlFlow::{Break, Continue};
use core::time::Duration;
use std::borrow::Cow;
use std::thread;
use std::time::Instant;

use backon::{BlockingRetryable as _, ExponentialBuilder};
use rasm_boat::{BusyReason, CreateSandbox, ErrorKind, Provider, Sandbox, SandboxState};
use rasm_ssh::Target;
use uuid::Uuid;

use super::{LABEL_PROJECT, LABEL_ROLE, Pool, PoolError, lease, millis, starts, wait};
use crate::base::BaseRecord;
use crate::paths::Paths;
use crate::state::{BasePin, Member, Role, Start, Step};
use crate::transport::{self, text};
use crate::{output, system};

// --- [VALUES] --------------------------------------------------------------------------

const LABEL_NO_ENVIRONMENT: &str = "boatparty.no-env";
const LABEL_BASE: &str = "boatparty.base";
pub(crate) const BUILDER_ENVIRONMENT: &str = "bp-builder";
const NO_BASE: &str = "blank";
const BUILDER_TTL_SECONDS: u64 = 3600;
const CREATE_LIMIT: Duration = Duration::from_mins(3);
const SSH_KEY_LIMIT: Duration = Duration::from_mins(3);
const CONNECT_RETRIES: usize = 5;
const PROBE_MIB: u32 = 32;
const PROBE_PASSES: u32 = 5;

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
    let Some((created, paid)) = create(pool, found)? else { return Ok(None) };
    let sandbox = running(pool, &found.name, created)?;
    let running = Instant::now();
    sandbox.is_degraded().then(|| output::note(format_args!("{}: {}. Using direct SSH", found.name, sandbox.condition())));
    pool.at(found, Step::Connecting)?;
    let target = connect(pool.paths, &pool.provider, &sandbox.id, true)?;
    let speed = thread_speed(&target);
    let start = Start { at, paid, starting_ms: millis(running.duration_since(began)), connecting_ms: millis(running.elapsed()), preparing_ms: 0 };
    let member = pool
        .store
        .member(&found.create_key, |held| {
            (held.thread_mib_per_second, held.start) = (speed, Some(start));
            held.environment = Some(sandbox.environment.clone());
            held.clone()
        })?
        .ok_or(PoolError::NoLease)?;
    Ok(Some(Provisioned { member, sandbox, target }))
}

fn running(pool: &Pool<'_>, name: &str, created: Sandbox) -> Result<Sandbox, PoolError> {
    wait::settle(created, &mut |sandbox| match sandbox.state {
        SandboxState::Running => Ok(Break(sandbox)),
        SandboxState::Starting => {
            thread::sleep(wait::poll_interval());
            wait::retry(|| pool.provider.get(&sandbox.id)).map(Continue).map_err(PoolError::from)
        }
        SandboxState::Error => Err(PoolError::MemberFailed { name: name.to_owned(), id: sandbox.id, message: sandbox.error }),
        SandboxState::Stopping | SandboxState::Stopped | SandboxState::Gone => Err(PoolError::Disappeared(sandbox.id)),
    })
}

fn create(pool: &Pool<'_>, member: &Member) -> Result<Option<(Sandbox, bool)>, PoolError> {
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
    let is_retried = |kind: &ErrorKind| wait::transient(kind) || matches!(kind, ErrorKind::Busy { reason: BusyReason::IdempotencyInProgress } | ErrorKind::AtCapacity);
    let asked = || {
        let mut key = Cow::Borrowed(member.create_key.as_str());
        wait::retry_for(CREATE_LIMIT, is_retried, || {
            pool.provider.create(&request, Some(&key)).inspect_err(|error| _ = matches!(error.kind(), ErrorKind::AtCapacity).then(|| key = Cow::Owned(Uuid::new_v4().to_string())))
        })
    };
    let needed = || {
        pool.store.update(|state| {
            let now = system::now_ms();
            let needed = !state.has_no_start(now) && state.waiting(stated, now) >= super::supply::available(state, project, now).max(1);
            (!needed).then(|| state.remove(&member.create_key));
            needed
        })
    };
    match builder || needed()? {
        false => return Ok(None),
        true => {}
    }
    let (sandbox, paid) = starts::start(&pool.store, &pool.provider, asked)?;
    let now = system::now_ms();
    pool.store.try_update(|state| {
        let held = state.find_mut(&member.create_key).ok_or(PoolError::NoLease)?;
        held.id = Some(sandbox.id.clone());
        held.auto_stop = ttl_seconds.map(|ttl| lease::stop_time(&sandbox, ttl, now));
        held.recovery.base_pin = Some(artifact.map_or(BasePin::Blank, |id| BasePin::Named(id.to_owned())));
        held.sync = record.as_ref().map_or_default(|record| record.sync.clone());
        held.bringing_up.iter_mut().for_each(|claim| (claim.step, claim.since) = (Step::Starting, now));
        _ = artifact.map(|id| (state.base_chosen, state.base) = (Some(id.to_owned()), record));
        Ok::<_, PoolError>(())
    })?;
    Ok(Some((sandbox, paid)))
}

fn thread_speed(target: &Target) -> Option<u32> {
    let probe = format!("python3 -c 'import hashlib,timeit;d=bytes({PROBE_MIB}<<20);print(round({PROBE_MIB}/min(timeit.repeat(lambda:hashlib.sha256(d).digest(),number=1,repeat={PROBE_PASSES}))))'");
    text(&transport::run_quiet(target, &probe).ok()?.stdout).parse().ok()
}

pub(crate) fn connect(paths: &Paths, provider: &Provider, id: &str, force: bool) -> Result<Target, PoolError> {
    let target = transport::sandbox(paths, id);
    match force {
        false if target.reachable() => Ok(target),
        _ => configure(paths, provider, id, target),
    }
}

fn configure(paths: &Paths, provider: &Provider, id: &str, target: Target) -> Result<Target, PoolError> {
    let public_key = transport::ensure_key(paths)?;
    let access = wait::retry_for(SSH_KEY_LIMIT, wait::ssh_not_ready, || provider.authorize_ssh_key(id, &public_key))?;
    target.close_master();
    transport::configure(paths, &target, &access)?;
    let poll = wait::poll_interval();
    let prepared = (|| {
        let output = transport::run_quiet(&target, &format!("mkdir -p {}", crate::runner::REMOTE_STATE_DIR)).map_err(|error| error.to_string())?;
        match output.status.code() {
            Some(255) | None => Err(text(&output.stderr)),
            Some(_) => Ok(output),
        }
    })
    .retry(ExponentialBuilder::new().with_min_delay(poll).with_max_delay(poll.saturating_mul(5)).with_max_times(CONNECT_RETRIES))
    .notify(|_, _| output::note(format_args!("SSH to {id} is not ready yet; retrying")))
    .call();
    match prepared {
        Ok(output) if output.status.success() => Ok(target),
        Ok(output) => Err(PoolError::Ssh { id: id.to_owned(), message: text(&output.stderr) }),
        Err(message) => Err(PoolError::SshUnreachable { id: id.to_owned(), message, condition: provider.get(id).map_or_else(|error| error.to_string(), |sandbox| sandbox.condition().to_string()) }),
    }
}
