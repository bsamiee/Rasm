# [RASM_BENCH_GRAPHS]

The same 44 workload definitions run in the Criterion timing, moving-allocation, process-counter, and Tango paired targets. Fixtures, independent oracles, and verification run outside the measured operations. Layout operations accept ownership, so their measured scope includes cloning a ready graph.

| [INDEX] | [DOMAIN]   | [SCALES]       | [REGIMES]                                                 | [WORKLOADS]                                                                                                           |
| :-----: | :--------- | :------------- | :-------------------------------------------------------- | :-------------------------------------------------------------------------------------------------------------------- |
|  [01]   | Dependency | 2,000 / 10,000 | Five wide layers / chain of eight-branch diamonds         | Lexicographic topological order, local and full propagation, SCC condensation                                         |
|  [02]   | Network    | 1,000 / 20,000 | Degree-six lattice / seeded preferential attachment       | Eight-source catchment, eight landmark-guided A* routes, eight-source Brandes, 16-source/16-sink Dinic, seeded Leiden |
|  [03]   | Layout     | 500 / 5,000    | Aligned / mirrored and neighboring edges across ten ranks | Sugiyama, initialized force layout                                                                                    |

- Ordered-index digests and a reachability oracle verify dependency operations. SCC validation includes the identity and endpoints of every original inter-component edge. Local and full invalidation have size-dependent allocation ceilings and no retained bytes
- Independent integer distances and shortest-path dependency recurrence verify path search and centrality. Feasible flow and an equal-capacity cut certify maximum flow; partition quality is independently recomputed
- Layouts preserve topology, extents, finite geometry, and enclosing bounds. Layered layouts must reduce the initial crossing count (or retain zero crossings); force layout must change edge lengths, not merely translate the starting centers. Repeated deterministic layouts must retain their node and routed-path geometry digest

The dependency crate implements Kosaraju condensation, not Tarjan; Tarjan is the independent SCC oracle. The force-layout implementation exposes fCoSE rather than Barnes-Hut. Its configured iteration count is 50, while the underlying solver sets the effective maximum to at least five times the vertex count and may converge earlier.
