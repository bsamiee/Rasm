use core::time::Duration;

use backon::{BlockingRetryable as _, ExponentialBuilder};
use rasm_boat::lifecycle::StartOutcome;
use rasm_boat::{Client, CreateSandbox, ProviderError, Sandbox};
use rasm_ssh::Target;
use tokio::time::Instant;
use uuid::Uuid;

use super::{LABEL_PROJECT, LABEL_ROLE, LABEL_SNAPSHOT, Pool, PoolError, START_LIMIT, millis, starts, supply, wait};
use crate::base::{self, BaseRecord};
use crate::paths::Paths;
use crate::provider::{LABEL_NO_ENVIRONMENT, ObservedEnvironment};
use crate::state::{AutoStop, BasePin, Creation, Member, Role, Start, StateError, Step};
use crate::transport::{self, TransferError, shell_quote, text};
use crate::{output, system};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug)]
pub(crate) struct Provisioned {
    pub(crate) member: Member,
    pub(crate) target: Target,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn provision(pool: &Pool<'_>, found: &Member) -> Result<Option<Provisioned>, PoolError> {
    let (at, began) = (system::now_ms(), Instant::now());
    let builder = found.role == Role::Builder;
    let reserve = || {
        pool.store
            .update(|state| {
                let now = system::now_ms();
                let needed = supply::needed(state, &pool.requirements, found, now);
                let held = state.claim_mut(&found.create_key)?.bringing_up.as_mut()?;
                (needed && held.step == Step::Starting).then(|| (held.step, held.since) = (Step::Connecting, now))
            })
            .map(|claim| claim.is_some())
    };
    create(pool, found)?.map_or(Ok(None), |(created, paid, restore)| {
        let age = created.created_at.map_or(Duration::ZERO, |created_at| Duration::from_millis(system::now_ms().saturating_sub(system::milliseconds(created_at))));
        let policy = wait::policy(START_LIMIT.saturating_sub(age.max(began.elapsed())));
        let id = created.id.clone();
        match created.wait_for_start(&pool.provider, policy, |_| still_needed(pool, found).map_err(PoolError::from))? {
            StartOutcome::Running(sandbox) if builder || reserve()? => {
                let start = Start { at, paid, starting_ms: millis(began.elapsed()), ..Start::default() };
                open_connection(pool, found, &sandbox, &start, restore)
            }
            StartOutcome::Failed(sandbox) => Err(PoolError::MemberFailed { name: found.name.clone(), id, message: sandbox.setup_error.or(sandbox.error) }),
            StartOutcome::Stopped(_) | StartOutcome::Missing => Err(PoolError::Disappeared { id }),
            StartOutcome::Running(_) | StartOutcome::Abandoned => Ok(None),
            StartOutcome::TimedOut => Err(PoolError::StartTimeout { id, waited: wait::seconds(START_LIMIT) }),
        }
    })
}

fn open_connection(pool: &Pool<'_>, reservation: &Member, sandbox: &Sandbox, start: &Start, restore: Option<BaseRecord>) -> Result<Option<Provisioned>, PoolError> {
    let connecting = Instant::now();
    sandbox.is_degraded().then(|| output::note(format_args!("{}: {}. Using direct SSH", reservation.name, sandbox.condition())));
    let target = transport::sandbox(pool.paths, &sandbox.id);
    let path = restore.as_ref().map(|_| base::record_path());
    let readback = configure(pool.paths, &pool.provider, &target, path.as_deref(), || still_needed(pool, reservation))?;
    readback
        .map(|bytes| {
            let record = restore.filter(|base| {
                !bytes.is_empty()
                    && output::decode::<BaseRecord>(&bytes)
                        .inspect_err(|error| tracing::debug!(error = %std::error::Report::new(error), "cannot read the restored base record"))
                        .is_ok_and(|disk| *base == BaseRecord { artifact: base.artifact.clone(), ..disk })
            });
            let speed = thread_speed(&target);
            let connected = Start { connecting_ms: millis(connecting.elapsed()), ..*start };
            let member = pool
                .store
                .member(target.alias(), |held| {
                    (held.thread_mib_per_second, held.start) = (speed, Some(connected));
                    held.environment = Some(ObservedEnvironment::from(sandbox));
                    record.into_iter().for_each(|base| (held.recovery.base_pin, held.sync) = (base.artifact.map(BasePin::Named), base.sync));
                    held.clone()
                })?
                .ok_or(PoolError::NoLease)?;
            Ok(Provisioned { member, target })
        })
        .transpose()
}

fn still_needed(pool: &Pool<'_>, member: &Member) -> Result<bool, StateError> {
    let current = (member.role == Role::Pool).then(|| pool.store.load()).transpose()?;
    Ok(current.is_none_or(|state| supply::needed(&state, &pool.requirements, member, system::now_ms())))
}

fn requested<T, E>(demand: Result<bool, StateError>, call: impl FnOnce() -> Result<T, E>) -> Result<Result<Option<T>, StateError>, E> {
    match demand {
        Ok(active) => active.then(call).transpose().map(Ok),
        Err(error) => Ok(Err(error)),
    }
}

fn create(pool: &Pool<'_>, member: &Member) -> Result<Option<(Sandbox, bool, Option<BaseRecord>)>, PoolError> {
    const BUILDER_TTL_SECONDS: u64 = Duration::from_hours(1).as_secs();
    let builder = member.role == Role::Builder;
    let project = &pool.project;
    let saved_base = || wait::retry(|| pool.provider.saved_snapshot(project.base_name()));
    let base = (!builder && (project.config.uses_base() || project.config.project.is_some())).then(saved_base).transpose()?.flatten().filter(|saved| saved.artifact.is_some());
    let record = match &base {
        Some(saved) => BaseRecord::of(pool.store.load()?.base, &pool.provider, saved)?,
        None => None,
    };
    let artifact = base.as_ref().and_then(|saved| saved.artifact.as_deref());
    let from = base.as_ref().map(|saved| saved.name.as_str());
    let size = project.settings.machine;
    output::note(format_args!("creating {} ({size} machine) from {}", member.name, from.unwrap_or("a blank disk")));
    let environment = member.role.environment(&project.config);
    let ttl_seconds = match member.role {
        Role::Builder => Some(BUILDER_TTL_SECONDS),
        Role::Pool => project.settings.idle_seconds(),
    };
    let labels = [
        Some((LABEL_PROJECT, project.name.as_str())),
        Some((LABEL_ROLE, member.role.into_str())),
        (environment.omit_credentials == Some(true)).then_some((LABEL_NO_ENVIRONMENT, "true")),
        builder.then(|| (LABEL_SNAPSHOT, project.base_name())),
    ];
    let request = CreateSandbox {
        name: Some(&member.name),
        size: Some(size),
        ttl_seconds: Some(ttl_seconds.into()),
        labels: labels.into_iter().flatten().collect(),
        environment,
        from,
        snapshots: Some(builder),
        fail_fast: Some(true),
        ..CreateSandbox::default()
    };
    let initial = match &member.create_key {
        Creation::Request(key) => Ok(*key),
        Creation::Existing(_) => Err(PoolError::NoLease),
    }?;
    let send = |key: &Uuid| requested(still_needed(pool, member), || pool.provider.create(&request, Some(&key.to_string())));
    let retry = |key, error: &ProviderError| error.retry_create(key, Uuid::new_v4);
    let (created, paid) = starts::start(&pool.store, &pool.provider, || wait::policy(Duration::from_mins(3)).retry_with(initial, send, retry))?;
    created?
        .map(|sandbox| {
            let now = system::now_ms();
            pool.store.try_update(|state| {
                let held = state.claim_mut(&member.create_key).ok_or(PoolError::NoLease)?;
                held.id = Some(sandbox.id.clone());
                held.auto_stop = sandbox.auto_stop_at.map(AutoStop::observed);
                held.size = Some(sandbox.size.unwrap_or(size));
                held.recovery.base_pin = from.is_none().then_some(BasePin::Blank);
                held.bringing_up.iter_mut().for_each(|claim| (claim.step, claim.since) = (Step::Starting, now));
                artifact.into_iter().for_each(|id| (state.base_chosen, state.base) = (Some(id.to_owned()), record.clone()));
                Ok((sandbox, paid, record))
            })
        })
        .transpose()
}

fn thread_speed(target: &Target) -> Option<u32> {
    const PROBE_MIB: u32 = 32;
    const PROBE_PASSES: u32 = 5;
    let probe = format!("python3 -c 'import hashlib,timeit;d=bytes({PROBE_MIB}<<20);print(round({PROBE_MIB}/min(timeit.repeat(lambda:hashlib.sha256(d).digest(),number=1,repeat={PROBE_PASSES}))))'");
    transport::run_quiet(target, &probe)
        .inspect_err(|error| output::note(format_args!("cannot measure thread speed: {error}")))
        .ok()
        .and_then(|output| u32::from_ascii_bytes(output.stdout.trim_ascii()).inspect_err(|error| output::note(format_args!("cannot read thread speed: {error}"))).ok())
}

pub(crate) fn connect(paths: &Paths, provider: &Client, id: &str, force: bool) -> Result<Target, PoolError> {
    let target = transport::sandbox(paths, id);
    match target {
        ready if !force && ready.reachable() => Ok(ready),
        pending => configure(paths, provider, &pending, None, || Ok(true))?.map(|_| pending).ok_or(PoolError::NoLease),
    }
}

fn configure(paths: &Paths, provider: &Client, target: &Target, readback: Option<&str>, demand: impl Fn() -> Result<bool, StateError>) -> Result<Option<Vec<u8>>, PoolError> {
    const SSH_KEY_LIMIT: Duration = Duration::from_mins(3);
    const CONNECT_RETRIES: usize = 5;
    let public_key = transport::ensure_key(paths)?;
    let id = target.alias();
    let sandbox = provider.sandbox(id);
    let access = wait::policy(SSH_KEY_LIMIT).retry_if(|| requested(demand(), || sandbox.authorize_ssh_key(&public_key)), ProviderError::can_retry_access)??;
    let read = core::fmt::from_fn(|out| readback.map_or(Ok(()), |path| write!(out, " && {{ cat -- {} 2>/dev/null || :; }}", shell_quote(path))));
    let initialize = format!("mkdir -p {}{read}", crate::runner::REMOTE_STATE_DIR);
    let prepare = || {
        let output = transport::run_quiet(target, &initialize)?;
        match output.status.code() {
            Some(255) | None => Err(TransferError::Ssh { step: "initializing the runner directory".to_owned(), status: output.status, stderr: text(&output.stderr) }),
            Some(_) => Ok(output),
        }
    };
    let open = |credentials| {
        _ = target.close_master();
        transport::configure(paths, target, &credentials)?;
        let interval = wait::poll_interval();
        (|| requested(demand(), prepare))
            .retry(ExponentialBuilder::new().with_min_delay(interval).with_max_delay(interval.saturating_mul(5)).with_max_times(CONNECT_RETRIES))
            .notify(|_, _| output::note(format_args!("SSH to {id} is not ready yet; retrying")))
            .call()
            .map_err(|source| PoolError::SshUnreachable { id: id.to_owned(), source, condition: provider.require(id).map(|current| current.condition().to_string()).map_err(Box::new) })?
            .map_err(PoolError::from)
    };
    match access.map_or(Ok(None), open)? {
        Some(output) if output.status.success() => Ok(Some(output.stdout)),
        Some(output) => Err(PoolError::Ssh { id: id.to_owned(), message: text(&output.stderr) }),
        None => Ok(None),
    }
}
