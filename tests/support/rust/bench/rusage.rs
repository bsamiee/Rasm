use core::mem::MaybeUninit;
use std::io;

use crate::errors::{CounterFault, Fault};
use crate::{BenchError, Id};

// --- [VALUES] --------------------------------------------------------------------------

pub(crate) const METRICS: [&str; 4] = ["instructions", "cycles", "p_cycles", "energy_nj"];

// --- [TYPES] ---------------------------------------------------------------------------

#[repr(C)]
struct RusageInfoV6 {
    uuid: [u8; 16],
    leading: [u64; 29],

    instructions: u64,
    cycles: u64,
    between: [u64; 8],
    p_cycles: u64,
    energy_nj: u64,

    trailing: [u64; 15],
}

impl RusageInfoV6 {
    #[expect(unsafe_code, reason = "The Darwin SDK specifies a full rusage_info_v6 output for this flavor")]
    fn read(pid: libc::pid_t) -> io::Result<Self> {
        const RUSAGE_INFO_V6: libc::c_int = 6;
        let mut info = MaybeUninit::<Self>::uninit();
        match unsafe { libc::proc_pid_rusage(pid, RUSAGE_INFO_V6, info.as_mut_ptr().cast::<libc::rusage_info_t>()) } {
            0 => Ok(unsafe { info.assume_init() }),
            _ => Err(io::Error::last_os_error()),
        }
    }

    const fn counters(self) -> [u64; METRICS.len()] { [self.instructions, self.cycles, self.p_cycles, self.energy_nj] }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

#[expect(unsafe_code, reason = "getpid has no inputs and returns the current process identity")]
pub(crate) fn measure(id: Id, operation: impl FnOnce()) -> Result<[u64; METRICS.len()], BenchError> {
    let pid = unsafe { libc::getpid() };
    let before = RusageInfoV6::read(pid).map_err(Fault::host(id))?.counters();
    operation();
    let after = RusageInfoV6::read(pid).map_err(Fault::host(id))?.counters();
    let unavailable = || Fault::Counters { id, reason: CounterFault::Unavailable };
    match core::array::from_fn(|index| after[index].checked_sub(before[index])) {
        [Some(instructions @ 1..), Some(cycles @ 1..), Some(p_cycles), Some(energy_nj)] => Ok([instructions, cycles, p_cycles, energy_nj]),
        _ => Err(unavailable().into()),
    }
}
