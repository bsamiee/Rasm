use core::num::NonZero;
use core::time::Duration;
use std::sync::LazyLock;
use std::sync::nonpoison::Mutex;

use sysinfo::{Pid, ProcessRefreshKind, ProcessStatus, ProcessesToUpdate, System};

// --- [VALUES] --------------------------------------------------------------------------

static PROCESSES: LazyLock<Option<Mutex<System>>> = LazyLock::new(|| System::new().ok().map(Mutex::new));

// --- [OPERATIONS] ----------------------------------------------------------------------

#[must_use]
pub fn started_at(pid: NonZero<u32>) -> Option<Duration> {
    let pid = Pid::from_u32(pid.get());
    let mut processes = PROCESSES.as_ref()?.lock();
    processes.refresh_processes_specifics(ProcessesToUpdate::Some(&[pid]), true, ProcessRefreshKind::nothing().without_tasks());
    processes.process(pid).filter(|process| !matches!(process.status(), ProcessStatus::Zombie | ProcessStatus::Dead)).map(|process| Duration::from_secs(process.start_time()))
}
