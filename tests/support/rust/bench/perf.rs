use core::cell::Cell;
use core::mem::DropGuard;

use perf_event::events::Hardware;
use perf_event::{Builder, Counter, Group};

use crate::errors::{CounterFault, Fault};
use crate::{BenchError, Id};

// --- [VALUES] --------------------------------------------------------------------------

pub(crate) const METRICS: [&str; 4] = ["instructions", "cycles", "cache_misses", "branch_misses"];

// --- [TYPES] ---------------------------------------------------------------------------

pub(crate) struct Counters {
    group: Group,
    members: [Counter; 3],
}

impl Counters {
    pub(crate) fn open() -> Result<Self, BenchError> {
        let mut group = Group::builder().event(Hardware::INSTRUCTIONS).build_group()?;
        let members = [Hardware::CPU_CYCLES, Hardware::CACHE_MISSES, Hardware::BRANCH_MISSES].try_map(|event| group.add(&Builder::new(event)))?;
        Ok(Self { group, members })
    }

    pub(crate) fn measure(&mut self, id: Id, operation: impl FnOnce()) -> Result<[u64; METRICS.len()], BenchError> {
        let before = self.group.read().map_err(Fault::host(id))?;
        self.group.reset().map_err(Fault::host(id))?;
        self.group.enable().map_err(Fault::host(id))?;

        let disabled = Cell::new(Ok(()));
        let interval = DropGuard::new(&mut self.group, |group| disabled.set(group.disable()));
        operation();
        drop(interval);
        disabled.into_inner().map_err(Fault::host(id))?;

        let after = self.group.read().map_err(Fault::host(id))?;
        let unavailable = || Fault::Counters { id, reason: CounterFault::Unavailable };
        let enabled = after.time_enabled().zip(before.time_enabled()).and_then(|(end, start)| end.checked_sub(start)).ok_or_else(unavailable)?;
        let running = after.time_running().zip(before.time_running()).and_then(|(end, start)| end.checked_sub(start)).ok_or_else(unavailable)?;
        match running.cmp(&enabled) {
            core::cmp::Ordering::Less => Err(Fault::Counters { id, reason: CounterFault::Multiplexed { running_ns: running.as_nanos(), enabled_ns: enabled.as_nanos() } }.into()),
            core::cmp::Ordering::Greater => Err(unavailable().into()),
            core::cmp::Ordering::Equal => {
                let [cycles, cache_misses, branch_misses] = &self.members;
                let values = [self.group.as_counter(), cycles, cache_misses, branch_misses].try_map(|counter| after.get(counter).map(|entry| entry.value()).ok_or_else(unavailable))?;
                match values {
                    [0, ..] | [_, 0, ..] => Err(unavailable().into()),
                    values => Ok(values),
                }
            }
        }
    }
}
