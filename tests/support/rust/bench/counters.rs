use crate::{BenchError, Case};

// --- [COMPOSITION] ---------------------------------------------------------------------

pub fn counters(cases: impl IntoIterator<Item = Case>) -> Result<(), BenchError> {
    cfg_select! {
        any(target_os = "macos", target_os = "linux") => {
            crate::qos::interactive(|| {
                let counters = &mut crate::Counters::open()?;
                crate::report::sampled(|case, held| counters.measure(case.id, || held.workload.call()).and_then(|counts| held.verify().map(|()| counts)), cases)
            })
        }
        _ => {
            drop(cases);
            Err(crate::error::Fault::CounterUnsupported.into())
        }
    }
}
