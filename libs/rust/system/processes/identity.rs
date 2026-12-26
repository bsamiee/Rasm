use core::cell::OnceCell;
use core::num::NonZero;
use core::time::Duration;
use std::io;

use sysinfo::{Pid, ProcessRefreshKind, ProcessStatus, ProcessesToUpdate, System};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Default)]
pub struct Processes(OnceCell<System>);

impl Processes {
    pub fn started_at(&mut self, pid: NonZero<u32>) -> io::Result<Option<Duration>> {
        let pid = Pid::from_u32(pid.get());
        let processes = self.0.get_mut_or_try_init(System::new).map_err(io::Error::other)?;
        processes.refresh_processes_specifics(ProcessesToUpdate::Some(&[pid]), true, ProcessRefreshKind::nothing().without_tasks());
        Ok(processes.process(pid).filter(|process| !matches!(process.status(), ProcessStatus::Zombie | ProcessStatus::Dead)).map(|process| Duration::from_secs(process.start_time())))
    }
}
