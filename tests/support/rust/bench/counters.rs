use crate::{BenchError, Case, qos};

// --- [CONSTANTS] -----------------------------------------------------------------------

const SAMPLES: usize = 10;

// --- [COMPOSITION] ---------------------------------------------------------------------

pub fn counters(cases: impl IntoIterator<Item = Case>) -> Result<(), BenchError> {
    qos::raise()?;
    cfg_select! {
        any(target_os = "macos", target_os = "linux") => {
            let counters = &mut crate::Counters::open()?;
            crate::report::sampled(SAMPLES, |case, held| counters.measure(case.id, || held.call()).and_then(|counts| held.verify().and(Ok(counts))), cases)
        }
        _ => {
            drop(cases);
            Err(crate::error::Fault::CounterUnsupported.into())
        }
    }
}
