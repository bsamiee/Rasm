use perf_event::events::Hardware;
use perf_event::{Builder, Counter, Group};

use crate::errors::{CounterFault, Fault};
use crate::{BenchError, Id};

// --- [SERVICES] ------------------------------------------------------------------------

pub(crate) struct Counters {
    group: Group,
    cycles: Counter,
    cache_misses: Counter,
    branch_misses: Counter,
}

impl Counters {
    pub(crate) fn open() -> Result<Self, BenchError> {
        let mut group = Group::builder().event(Hardware::INSTRUCTIONS).build_group()?;
        let [cycles, cache_misses, branch_misses] = [Hardware::CPU_CYCLES, Hardware::CACHE_MISSES, Hardware::BRANCH_MISSES].try_map(|event| group.add(&Builder::new(event)))?;
        Ok(Self { group, cycles, cache_misses, branch_misses })
    }

    pub(crate) fn measure(&mut self, id: Id, operation: impl FnOnce()) -> Result<[(&'static str, u64); 4], BenchError> {
        self.group.reset().map_err(Fault::host(id))?;
        self.group.enable().map_err(Fault::host(id))?;
        operation();
        self.group.disable().map_err(Fault::host(id))?;
        let counts = self.group.read().map_err(Fault::host(id))?;
        match (counts.time_enabled(), counts.time_running(), counts[self.group.as_counter()], counts[&self.cycles]) {
            (Some(enabled), Some(running), ..) if running < enabled =>
                Err(Fault::Counters { id, reason: CounterFault::Multiplexed { running_ns: running.as_nanos(), enabled_ns: enabled.as_nanos() } }.into()),
            (.., 0, _) | (.., 0) => Err(Fault::Counters { id, reason: CounterFault::Unavailable }.into()),
            (.., instructions, cycles) => Ok([("instructions", instructions), ("cycles", cycles), ("cache_misses", counts[&self.cache_misses]), ("branch_misses", counts[&self.branch_misses])]),
        }
    }
}
