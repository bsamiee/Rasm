#![feature(default_field_values)]

use crate::workloads::Domain;

// --- [COMPOSITION] ---------------------------------------------------------------------

mod timing;
mod workloads;

fn main() { timing::run(Domain::DynamicSimulation); }
