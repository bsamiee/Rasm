use core::hint::black_box;
use std::alloc::System;

use clap::Parser as _;
use rasm_bench::{BenchError, CountingAlloc, NativeOptions, NativeReport, assert_digest, must};
use rasm_bench_terminal::{NATIVE_SAMPLES, cases};

// --- [CONSTANTS] -----------------------------------------------------------------------

#[global_allocator]
static ALLOCATOR: CountingAlloc = CountingAlloc::new(System);

// --- [COMPOSITION] ---------------------------------------------------------------------

fn report(options: NativeOptions) -> Result<(), BenchError> {
    let reports = cases()?
        .into_iter()
        .filter(|case| options.matches(&format!("{}/batch", case.name)))
        .map(|mut case| {
            case.verify()?;
            let samples = (0..NATIVE_SAMPLES)
                .map(|_| {
                    let (measured, sample) = ALLOCATOR.measure(|| black_box(black_box(&mut case).measure()))?;
                    assert_digest(case.expected, measured?)?;
                    sample.require_zero_alloc()?;
                    sample.require_no_retained()?;
                    Ok(sample)
                })
                .collect::<Result<Vec<_>, BenchError>>()?;
            NativeReport::allocation(&format!("{}/batch", case.name), case.expected, &samples)
        })
        .collect::<Result<Vec<_>, _>>()?;
    options.write(&reports)
}

fn main() { must(report(NativeOptions::parse())); }
