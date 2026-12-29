use core::cell::Cell;
use core::iter;
use core::mem::DropGuard;
use core::time::Duration;

use itertools::Itertools as _;
use perf_event::events::Hardware;
use perf_event::{Builder, Counter, Group, GroupData};

use crate::errors::{CounterFault, Fault};
use crate::{BenchError, Id};

// --- [VALUES] --------------------------------------------------------------------------

pub(crate) const EVENTS: [(&str, Hardware); 4] =
    [("instructions", Hardware::INSTRUCTIONS), ("cycles", Hardware::CPU_CYCLES), ("cache_misses", Hardware::CACHE_MISSES), ("branch_misses", Hardware::BRANCH_MISSES)];

// --- [TYPES] ---------------------------------------------------------------------------

pub(crate) struct Counters {
    group: Group,
    members: [Counter; EVENTS.len() - 1],
}

impl Counters {
    pub(crate) fn open() -> Result<Self, BenchError> {
        let [(_, leader), events @ ..] = EVENTS;
        let mut group = Group::builder().event(leader).build_group()?;
        let members = events.try_map(|(_, event)| group.add(&Builder::new(event)))?;
        Ok(Self { group, members })
    }

    pub(crate) fn measure(&mut self, id: Id, operation: impl FnOnce()) -> Result<[u64; EVENTS.len()], BenchError> {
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
        let elapsed = |time: fn(&GroupData) -> Option<Duration>| time(&after)?.checked_sub(time(&before)?);
        let enabled = elapsed(GroupData::time_enabled).ok_or_else(unavailable)?;
        let running = elapsed(GroupData::time_running).ok_or_else(unavailable)?;
        match running.cmp(&enabled) {
            core::cmp::Ordering::Less => Err(Fault::Counters { id, reason: CounterFault::Multiplexed { running_ns: running.as_nanos(), enabled_ns: enabled.as_nanos() } }.into()),
            core::cmp::Ordering::Greater => Err(unavailable().into()),
            core::cmp::Ordering::Equal => iter::once(self.group.as_counter())
                .chain(&self.members)
                .filter_map(|counter| after.get(counter).map(|entry| entry.value()))
                .collect_array::<{ EVENTS.len() }>()
                .filter(|[instructions, cycles, ..]| *instructions != 0 && *cycles != 0)
                .ok_or_else(|| unavailable().into()),
        }
    }
}
