use core::num::NonZero;

use crate::BenchError;

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct RusageCounters {
    pub instructions: u64,
    pub cycles: u64,
    pub phys_footprint: u64,
    pub resident_size: u64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct CounterSample {
    pub instructions: NonZero<u64>,
    pub cycles: NonZero<u64>,
    pub phys_footprint: u64,
    pub resident_size: u64,
}

impl RusageCounters {
    #[cfg(target_os = "macos")]
    pub fn capture() -> Result<Self, BenchError> {
        use libproc::libproc::pid_rusage::{RUsageInfoV4, pidrusage};
        let pid = i32::try_from(std::process::id()).map_err(|error| BenchError::Rusage(error.to_string()))?;
        let info = pidrusage::<RUsageInfoV4>(pid).map_err(BenchError::Rusage)?;
        (info.ri_instructions > 0 && info.ri_cycles > 0)
            .then_some(Self { instructions: info.ri_instructions, cycles: info.ri_cycles, phys_footprint: info.ri_phys_footprint, resident_size: info.ri_resident_size })
            .ok_or(BenchError::CounterUnavailable)
    }

    #[cfg(not(target_os = "macos"))]
    pub const fn capture() -> Result<Self, BenchError> { Err(BenchError::UnsupportedCounters) }

    pub fn delta_since(self, before: Self) -> Result<CounterSample, BenchError> {
        let instructions = self.instructions.checked_sub(before.instructions).ok_or(BenchError::CounterRegression)?;
        let cycles = self.cycles.checked_sub(before.cycles).ok_or(BenchError::CounterRegression)?;
        Ok(CounterSample {
            instructions: NonZero::new(instructions).ok_or(BenchError::CounterUnavailable)?,
            cycles: NonZero::new(cycles).ok_or(BenchError::CounterUnavailable)?,
            phys_footprint: self.phys_footprint,
            resident_size: self.resident_size,
        })
    }

    pub fn measure<T>(operation: impl FnOnce() -> T) -> Result<(T, CounterSample), BenchError> {
        let before = Self::capture()?;
        let result = operation();
        Ok((result, Self::capture()?.delta_since(before)?))
    }
}
