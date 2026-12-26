use core::fmt::Display;
use core::mem;
use core::time::Duration;
use std::env;
use std::path::PathBuf;
use std::process::{Command, Stdio};

use rasm_boat::{Provider, ProviderError, Sandbox};

use super::{Pool, PoolError, supply, wait};
use crate::account::Settings;
use crate::commands::route::HELPER;
use crate::errors::AppError;
use crate::runner::Host;
use crate::state::{AutoStop, Broken, Lease, Member, Service, Store};
use crate::{output, sync, system};

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn idle_ttl(settings: &Settings, starts_refused: bool) -> Option<u64> { settings.idle_seconds().filter(|_| !starts_refused) }

pub(super) fn stop_time(sandbox: &Sandbox, ttl_seconds: u64, now: u64) -> AutoStop {
    let at_ms = sandbox.auto_stop_at.map_or_else(|| now.saturating_add(ttl_seconds.saturating_mul(1000)), system::milliseconds);
    AutoStop { at_ms, ttl_seconds }
}

pub(crate) fn set_ttl(provider: &Provider, store: &Store, id: &str, ttl_seconds: Option<u64>) -> Result<Sandbox, ProviderError> {
    provider.set_auto_stop(id, ttl_seconds).inspect(|sandbox| {
        let stop = ttl_seconds.map(|ttl| stop_time(sandbox, ttl, system::now_ms()));
        store.member(id, |member| member.auto_stop = stop).map_or_else(|error| output::note(format_args!("could not record the stop time of {id}: {error}")), drop);
    })
}

pub(crate) fn mark_broken(store: &Store, id: &str, reason: impl Display) -> Result<(), PoolError> {
    store.member(id, |member| {
        member.broken.get_or_insert_with(|| Broken { reason: reason.to_string(), at: system::now_ms() });
    })?;
    Ok(())
}

pub(crate) fn finish(pool: &Pool<'_>, key: &str, change: impl FnOnce(&mut Member)) -> Result<(), PoolError> {
    let due = pool.store.try_update(|state| {
        let member = state.find_mut(key).ok_or(PoolError::NoLease)?;
        member.leases.retain(|lease| lease.pid != std::process::id());
        member.drop_dead_leases();
        change(member);
        Ok::<_, PoolError>(supply::is_due(state, &pool.project, system::now_ms()))
    })?;
    due.then(|| supply::request(&pool.store, &pool.project));
    Ok(())
}

pub(crate) fn record_run(store: &Store, key: &str, nonce: &str) -> Result<(), PoolError> { change_own(store, key, |lease| lease.run = Some(nonce.to_owned())) }

pub(crate) fn share(store: &Store, key: &str) -> Result<(), PoolError> { change_own(store, key, |lease| lease.shared = true) }

fn change_own(store: &Store, key: &str, change: impl FnOnce(&mut Lease)) -> Result<(), PoolError> {
    store.try_update(|state| {
        let lease = state.find_mut(key).ok_or(PoolError::NoLease).and_then(own)?;
        change(lease);
        Ok(())
    })
}

pub(crate) fn check_ports(member: &Member, ports: &[u16]) -> Result<(), PoolError> {
    let pid = std::process::id();
    let serving = member.live_leases().filter(|lease| lease.pid != pid).filter_map(|lease| Some((lease, lease.service.as_ref()?)));
    match serving.into_iter().find_map(|(lease, service)| Some((lease, service, *ports.iter().find(|port| service.ports.contains(port))?))) {
        None => Ok(()),
        Some((lease, service, port)) => Err(PoolError::AlreadyServing {
            port,
            url: service.forwards.iter().find(|forward| forward.remote_port == port && service.started).map(|forward| forward.url.clone()),
            pid: lease.pid,
            age: wait::seconds(Duration::from_millis(system::now_ms().saturating_sub(lease.started_at))),
        }),
    }
}

pub(crate) fn serve(store: &Store, key: &str, service: Service) -> Result<(), PoolError> {
    store.try_update(|pool| {
        let member = pool.find_mut(key).ok_or(PoolError::NoLease)?;
        check_ports(member, &service.ports)?;
        own(member)?.service = Some(service);
        Ok(())
    })
}

pub(crate) fn set_started(store: &Store, key: &str, started: bool) -> Result<(), PoolError> {
    store.try_update(|pool| {
        let lease = pool.find_mut(key).ok_or(PoolError::NoLease).and_then(own)?;
        lease.service.as_mut().ok_or(PoolError::NoLease)?.started = started;
        lease.shared |= started;
        Ok(())
    })
}

fn own(member: &mut Member) -> Result<&mut Lease, PoolError> { member.leases.iter_mut().find(|lease| lease.pid == std::process::id()).ok_or(PoolError::NoLease) }

pub(crate) fn cancel_orphaned_runs(store: &Store, held: &Member, host: &Host, project: &str) -> Result<usize, AppError> {
    let id = held.id.as_deref().ok_or(PoolError::NoLease)?;
    let nonces = (!held.orphaned_runs.is_empty()).then(|| store.member(id, |member| mem::take(&mut member.orphaned_runs))).transpose()?.flatten().unwrap_or_default();
    nonces.iter().for_each(|nonce| {
        sync::invoke(host, &["cancel-run", project, &format!("nonce={nonce}")].map(str::to_owned), None, Duration::from_mins(1))
            .map_or_else(|error| output::note(format_args!("could not cancel the orphaned command: {error}")), drop)
    });
    Ok(nonces.len())
}

pub(crate) fn detach(task: impl IntoIterator<Item = impl AsRef<std::ffi::OsStr>>) {
    let spawned = system::own_executable().and_then(|program| {
        let manager =
            env::var_os("XDG_RUNTIME_DIR").map(PathBuf::from).map(|folder| fs_err::exists(folder.join("systemd/private"))).transpose()?.filter(|&available| available).and_then(
                |_| match which::which("systemd-run") {
                    Ok(path) => Some(path),
                    Err(error) => {
                        output::note(format_args!("starting helper directly: {error}"));
                        None
                    }
                },
            );
        let mut command = Command::new(manager.as_ref().unwrap_or(&program));
        command.args(manager.iter().flat_map(|_| ["--user", "--scope", "--quiet", "--collect", "--"])).args(manager.as_ref().map(|_| &program));
        command.arg(HELPER).args(task).stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null());
        tokio::process::Command::from(command).spawn()
    });
    spawned.map_or_else(|error| output::note(format_args!("warning: cannot start a detached helper: {error}")), drop);
}
