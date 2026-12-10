use core::error::Error;
use core::hint::black_box;
use std::io;
use std::path::Path;

use rasm_bench::{BenchError, NativeOptions, NativeReport, assert_digest};

use crate::workloads::{Case, Outcome};

// --- [CONSTANTS] ------------------------------------------------------------------------

const NATIVE_SAMPLES: usize = 10;

// --- [OPERATIONS] -----------------------------------------------------------------------

pub(crate) fn run<S>(
    measure: impl Fn(Case, &str, &Path) -> Outcome<(u64, S)>,
    report: impl Fn(&str, u64, &[S]) -> Result<NativeReport, BenchError>,
    options: &NativeOptions,
    echo_executable: &str,
    scratch: &Path,
) -> Outcome<()> {
    #[cfg(target_os = "macos")]
    rasm_bench::request_interactive_qos()?;
    let prepared = Case::all()
        .filter(|case| options.matches(&case.name()))
        .map(|case| {
            let expected = case.expected();
            assert_digest(expected, case.run(echo_executable, scratch)?)?;
            Ok::<_, Box<dyn Error + Send + Sync>>((case, expected))
        })
        .collect::<Outcome<Vec<_>>>()?;
    let reports = prepared
        .into_iter()
        .map(|(case, expected)| {
            assert_digest(expected, case.run(echo_executable, scratch)?)?;
            let samples = core::iter::repeat_with(|| {
                let (actual, sample) = measure(case, echo_executable, scratch).map_err(|error| io::Error::other(format!("{}: {error}", case.name())))?;
                assert_digest(expected, black_box(actual))?;
                Ok::<_, Box<dyn Error + Send + Sync>>(sample)
            })
            .take(NATIVE_SAMPLES)
            .collect::<Outcome<Vec<_>>>()?;
            Ok::<_, Box<dyn Error + Send + Sync>>(report(&case.name(), expected, &samples)?)
        })
        .collect::<Outcome<Vec<_>>>()?;
    Ok(options.write(&reports)?)
}
