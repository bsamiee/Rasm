use core::num::NonZero;
use core::time::Duration;
use std::path::PathBuf;
use std::{env, io};

use jiff::Timestamp;
use rasm_processes::identity::Processes;

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn own_executable() -> io::Result<PathBuf> { env::current_exe().and_then(fs_err::canonicalize) }

pub(crate) fn milliseconds(at: Timestamp) -> u64 { at.as_millisecond().max(0).unsigned_abs() }

pub(crate) fn now_ms() -> u64 { milliseconds(Timestamp::now()) }

pub(crate) fn liveness() -> impl FnMut(u32, u64) -> bool {
    let mut processes = Processes::default();
    move |pid, since| NonZero::new(pid).is_some_and(|pid| match processes.started_at(pid) {
        Ok(start) => start.is_some_and(|start| start <= Duration::from_millis(since)),
        Err(source) => {
            tracing::warn!(pid, %source, "cannot determine process start time");
            true
        }
    })
}
