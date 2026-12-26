use core::num::NonZero;
use core::time::Duration;
use std::path::PathBuf;
use std::{env, io};

use jiff::Timestamp;
use rasm_processes::identity::started_at;

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn own_executable() -> io::Result<PathBuf> { env::current_exe().and_then(fs_err::canonicalize) }

pub(crate) fn now_ms() -> u64 { Timestamp::now().as_millisecond().cast_unsigned() }

pub(crate) fn runs_since(pid: u32, since: u64) -> bool { NonZero::new(pid).and_then(started_at).is_some_and(|start| start <= Duration::from_millis(since)) }
