use rasm_bench::Case;

// --- [COMPOSITION] ---------------------------------------------------------------------

mod dependency_graph;
mod graph_layout;
mod network_analysis;

pub(crate) fn cases() -> impl Iterator<Item = Case> { dependency_graph::cases().chain(network_analysis::cases()).chain(graph_layout::cases()) }
