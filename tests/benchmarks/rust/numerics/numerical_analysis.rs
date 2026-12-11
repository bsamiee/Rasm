#![feature(default_field_values, deref_patterns)]

use crate::workloads::Domain;

// --- [COMPOSITION] ---------------------------------------------------------------------

mod timing;
mod workloads;

fn main() { timing::run(Domain::NumericalAnalysis); }
