use core::iter::repeat_with;

use rasm_bench::{BenchError, NativeOptions, NativeReport, assert_digest};

use crate::workloads::{Failure, Fixture, GROUP, cases};

// --- [CONSTANTS] -----------------------------------------------------------------------

const NATIVE_SAMPLES: usize = 10;

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn measure_native<S>(
    measure: impl Fn(&Fixture) -> Result<(u64, S), Failure>,
    report: impl Fn(&str, u64, &[S]) -> Result<NativeReport, BenchError>,
    options: &NativeOptions,
) -> Result<(), Failure> {
    #[cfg(target_os = "macos")]
    rasm_bench::request_interactive_qos()?;
    let reports = cases()
        .map(|case| (format!("{GROUP}/{}", case.id()), case))
        .filter(|(name, _)| options.matches(name))
        .map(|(name, case)| {
            let fixture = Fixture::new(case);
            let expected = fixture.run()?;
            let samples = repeat_with(|| {
                let (actual, sample) = measure(&fixture)?;
                assert_digest(expected, actual)?;
                Ok::<_, Failure>(sample)
            })
            .take(NATIVE_SAMPLES)
            .collect::<Result<Vec<_>, _>>()?;
            Ok::<_, Failure>(report(&name, expected, &samples)?)
        })
        .collect::<Result<Vec<_>, _>>()?;
    Ok(options.write(&reports)?)
}
