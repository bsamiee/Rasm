#![expect(clippy::disallowed_methods, reason = "gungraun::main! reads its runner arguments through std::env::args")]

// --- [COMPOSITION] ---------------------------------------------------------------------

mod workloads;

rasm_bench::instructions!(workloads::cases());
