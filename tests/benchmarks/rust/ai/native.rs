use core::hint::black_box;
use std::path::Path;

use rasm_bench::{BenchError, NativeOptions, NativeReport, assert_digest};

use crate::workloads::{AiBenchError, Case, Outcome};

// --- [ERRORS] ---------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
pub(crate) enum NativeError {
    #[error(transparent)]
    Bench(#[from] BenchError),
    #[error(transparent)]
    Io(#[from] std::io::Error),
    #[error(transparent)]
    Workload(#[from] AiBenchError),
    #[error("benchmark {name} failed")]
    Case {
        name: String,
        #[source]
        source: Box<AiBenchError>,
    },
}

// --- [OPERATIONS] -----------------------------------------------------------------------

pub(crate) fn run<S>(
    measure: impl Fn(Case, &str, &Path) -> Outcome<(u64, S)>,
    report: impl Fn(&str, u64, &[S]) -> Result<NativeReport, BenchError>,
    options: &NativeOptions,
    echo_executable: &str,
    scratch: &Path,
) -> Result<(), NativeError> {
    const NATIVE_SAMPLES: usize = 10;
    #[cfg(target_os = "macos")]
    rasm_bench::request_interactive_qos()?;
    let prepared = Case::all()
        .filter(|case| options.matches(&case.name()))
        .map(|case| {
            let expected = case.expected();
            assert_digest(expected, case.run(echo_executable, scratch)?)?;
            Ok((case, expected))
        })
        .collect::<Result<Vec<_>, NativeError>>()?;
    let reports = prepared
        .into_iter()
        .map(|(case, expected)| {
            assert_digest(expected, case.run(echo_executable, scratch)?)?;
            let samples = core::iter::repeat_with(|| {
                let (actual, sample) = measure(case, echo_executable, scratch).map_err(|source| NativeError::Case { name: case.name(), source: Box::new(source) })?;
                assert_digest(expected, black_box(actual))?;
                Ok(sample)
            })
            .take(NATIVE_SAMPLES)
            .collect::<Result<Vec<_>, NativeError>>()?;
            Ok(report(&case.name(), expected, &samples)?)
        })
        .collect::<Result<Vec<_>, NativeError>>()?;
    Ok(options.write(&reports)?)
}
