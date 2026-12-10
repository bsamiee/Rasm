#![feature(default_field_values)]

use crate::workloads::Scenario;

// --- [COMPOSITION] ----------------------------------------------------------------------

mod timing;
mod workloads;

fn main() { timing::run(Scenario::all().filter(|scenario| matches!(scenario, Scenario::Epw(_) | Scenario::Comfort(..) | Scenario::Grid { .. }))); }
