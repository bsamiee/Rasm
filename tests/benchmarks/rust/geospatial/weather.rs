use rasm_bench_geospatial::{Scenario, timing};

// --- [COMPOSITION] ----------------------------------------------------------------------

fn main() { timing(Scenario::weather()); }
