# [RASM_BENCH_GRAPHS]

Criterion timing, moving-allocation, process-counter, and Tango paired targets run the same 44 workload definitions. Fixtures, independent oracles, and verification run outside measured operations. Layout operations take ownership, so their measured scope includes cloning a ready graph.

| [INDEX] | [DOMAIN]   | [SCALES]       | [REGIMES]                                                 |
| :-----: | :--------- | :------------- | :-------------------------------------------------------- |
|  [01]   | Dependency | 2,000 / 10,000 | Five wide layers / chain of eight-branch diamonds         |
|  [02]   | Network    | 1,000 / 20,000 | Degree-six lattice / seeded preferential attachment       |
|  [03]   | Layout     | 500 / 5,000    | Aligned / mirrored and neighboring edges across ten ranks |

[WORKLOADS]:
- Dependency: lexicographic topological order, local and full propagation, SCC condensation
- Network: eight-source catchment, eight landmark-guided A* routes, eight-source Brandes, 16-source/16-sink Dinic, seeded Leiden
- Layout: Sugiyama, initialized force layout

[ORACLES]:
- Ordered-index digests and a reachability oracle verify dependency operations
  - SCC validation includes the identity and endpoints of every original inter-component edge
  - Local and full invalidation have size-dependent allocation ceilings and no retained bytes
- Independent integer distances and shortest-path dependency recurrence verify path search and centrality
  - Feasible flow and an equal-capacity cut certify maximum flow, and partition quality is independently recomputed
- Layouts preserve topology, extents, finite geometry, and enclosing bounds
  - Layered layouts must reduce the initial crossing count or keep zero crossings
  - Force layout must change edge lengths, not merely translate the starting centers
  - Repeated deterministic layouts must keep their node and routed-path geometry digest

Dependency crate implements Kosaraju condensation, not Tarjan, and Tarjan serves as the independent SCC oracle. Force-layout implementation exposes fCoSE in place of Barnes-Hut. Its configured iteration count is 50, while the underlying solver sets the effective maximum to at least five times the vertex count and can converge earlier.
