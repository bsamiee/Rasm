use std::{io, process};

use serde::Serialize;

use crate::error::Fault;
use crate::{BenchError, Id};

// --- [CONSTANTS] -----------------------------------------------------------------------

const RUSAGE_INFO_V6: libc::c_int = 6;

// --- [MODELS] --------------------------------------------------------------------------

#[repr(C)]
#[derive(Default)]
struct RusageInfoV6 {
    uuid: [u8; 16],
    leading: [u64; 29],
    instructions: u64,
    cycles: u64,
    between: [u64; 7],
    p_instructions: u64,
    p_cycles: u64,
    energy_nj: u64,
    p_energy_nj: u64,
    trailing: [u64; 14],
}

#[derive(Debug, Clone, Copy, Serialize)]
pub(crate) struct Counts {
    instructions: u64,
    cycles: u64,
    p_cycles: u64,
    energy_nj: u64,
}

// --- [SERVICES] ------------------------------------------------------------------------

#[derive(Debug)]
pub(crate) struct Counters {
    pid: libc::pid_t,
}

impl Counters {
    pub(crate) fn open() -> Result<Self, BenchError> { Ok(Self { pid: libc::pid_t::try_from(process::id()).map_err(io::Error::other)? }) }

    pub(crate) fn measure(&self, id: Id, operation: impl FnOnce()) -> Result<Counts, BenchError> {
        let before = self.read()?;
        operation();
        let after = self.read()?;
        let advanced = |count: fn(&RusageInfoV6) -> u64| count(&after).checked_sub(count(&before)).ok_or_else(|| BenchError::from(Fault::CounterUnavailable { id }));
        match (advanced(|info| info.instructions)?, advanced(|info| info.cycles)?) {
            (0, _) | (_, 0) => Err(Fault::CounterUnavailable { id }.into()),
            (instructions, cycles) => Ok(Counts {
                instructions,
                cycles,
                p_cycles: advanced(|info| info.p_cycles)?,
                energy_nj: advanced(|info| info.energy_nj)?,
            }),
        }
    }

    #[expect(unsafe_code, reason = "proc_pid_rusage writes a caller-owned rusage_info_v6 of the SDK layout for flavor RUSAGE_INFO_V6, through the pointer its rusage_info_t parameter names")]
    fn read(&self) -> io::Result<RusageInfoV6> {
        let mut info = RusageInfoV6::default();
        match unsafe { libc::proc_pid_rusage(self.pid, RUSAGE_INFO_V6, (&raw mut info).cast::<libc::rusage_info_t>()) } {
            0 => Ok(info),
            _ => Err(io::Error::last_os_error()),
        }
    }
}
