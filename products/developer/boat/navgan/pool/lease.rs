use core::fmt::Display;
use core::time::Duration;
use std::env;
use std::path::PathBuf;
use std::process::{Command, Stdio};

use rasm_boat::lifecycle::UpdateSandbox;
use rasm_boat::{Client, ProviderError, Sandbox};

use super::{PoolError, wait};
use crate::cli::{HELPER, Task};
use crate::state::{AutoStop, Broken, Member, Store};
use crate::{output, system};

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn set_ttl(provider: &Client, store: &Store, id: &str, ttl_seconds: Option<u64>, extend_only: bool) -> Result<Sandbox, ProviderError> {
    let changes = UpdateSandbox { ttl_seconds: Some(ttl_seconds.into()), extend_only, ..UpdateSandbox::default() };
    provider.update(id, &changes).inspect(|sandbox| {
        let stop = sandbox.auto_stop_at.map(AutoStop::observed);
        store.member(id, |member| member.auto_stop = stop).map_or_else(|error| output::note(format_args!("could not record the stop time of {id}: {error}")), drop);
    })
}

pub(crate) fn mark_broken(store: &Store, id: &str, reason: impl Display) -> Result<(), PoolError> {
    store.member(id, |member| {
        member.broken.get_or_insert_with(|| Broken { reason: reason.to_string(), at: system::now_ms() });
    })?;
    Ok(())
}

pub(crate) fn check_ports(member: &Member, ports: &[u16]) -> Result<(), PoolError> {
    let pid = std::process::id();
    let conflict = member.live_leases().filter(|lease| lease.pid != pid).find_map(|lease| {
        let service = lease.service.as_ref()?;
        let port = ports.iter().copied().find(|port| service.ports.contains(port))?;
        let url = service.forwards.iter().find(|forward| service.started && forward.remote_port == port).map(|forward| forward.url.clone());
        let age = wait::seconds(Duration::from_millis(system::now_ms().saturating_sub(lease.started_at)));
        Some(PoolError::AlreadyServing { port, url, pid: lease.pid, age })
    });
    conflict.map_or(Ok(()), Err)
}

pub(crate) fn detach(task: Task) {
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
        command.args([HELPER, task.into_str()]).stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null());
        match task {
            Task::Base { project } => command.arg(project),
            Task::Supply { project, revision } => command.arg(project).args(revision),
            Task::Prune { project, ids } => command.current_dir("/").arg(project).args(ids),
        };
        tokio::process::Command::from(command).spawn()
    });
    spawned.map_or_else(|error| output::note(format_args!("warning: cannot start a detached helper: {error}")), drop);
}
