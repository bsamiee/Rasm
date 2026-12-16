use perf_event::events::Hardware;
use perf_event::{Builder, Counter, Group};
use serde::Serialize;

use crate::error::{Fault, InvalidCase};
use crate::{BenchError, Id};

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, Serialize)]
pub(crate) struct Counts {
    instructions: u64,
    cycles: u64,
    cache_misses: u64,
    branch_misses: u64,
}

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

    pub(crate) fn measure(&mut self, id: Id, operation: impl FnOnce()) -> Result<Counts, BenchError> {
        self.group.reset().map_err(Fault::host(id))?;
        self.group.enable().map_err(Fault::host(id))?;
        operation();
        self.group.disable().map_err(Fault::host(id))?;
        let counts = self.group.read().map_err(Fault::host(id))?;
        match (counts.time_enabled(), counts.time_running(), counts[self.group.as_counter()], counts[&self.cycles]) {
            (Some(enabled), Some(running), ..) if running < enabled => Err(Fault::Multiplexed { id, running_ns: running.as_nanos(), enabled_ns: enabled.as_nanos() }.into()),
            (.., 0, _) | (.., 0) => Err(Fault::Case { id, reason: InvalidCase::CounterUnavailable }.into()),
            (.., instructions, cycles) => Ok(Counts { instructions, cycles, cache_misses: counts[&self.cache_misses], branch_misses: counts[&self.branch_misses] }),
        }
    }
}
