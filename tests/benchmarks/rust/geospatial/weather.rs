#![feature(default_field_values, deref_patterns)]

use crate::workloads::Scenario;

// --- [COMPOSITION] ----------------------------------------------------------------------

mod timing;
mod workloads;

fn main() {
    timing::run(Scenario::all().filter(|scenario| match scenario {
        Scenario::Epw(_) | Scenario::Comfort(..) | Scenario::Grid { .. } => true,
        Scenario::Dome(_) | Scenario::Exposure(..) | Scenario::Projection(..) | Scenario::Frame(..) => false,
    }));
}
