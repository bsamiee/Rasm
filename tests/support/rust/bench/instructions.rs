// --- [COMPOSITION] ---------------------------------------------------------------------

#[macro_export]
macro_rules! instructions {
    ($cases:expr) => {
        #[::gungraun::library_benchmark]
        #[benches::case(iter = $cases, setup = $crate::Case::staged, teardown = $crate::Held::confirm)]
        fn case(mut held: $crate::Held) -> $crate::Held {
            held.call();
            held
        }

        ::gungraun::library_benchmark_group!(name = cases; benchmarks = case);
        ::gungraun::main!(library_benchmark_groups = cases);
    };
}
