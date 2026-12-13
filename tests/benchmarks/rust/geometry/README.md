# [RASM_BENCH_GEOMETRY]

Criterion, moving-allocation, DHAT heap, process-counter, and Tango targets share 31 workload definitions and independent geometric checks. Fixture construction and correctness checks run outside measurements. Criterion and process counters exclude result destruction; the Tango sampler and the allocation and heap targets include it, the latter two to verify that no heap storage remains live.

| [INDEX] | [DOMAIN]     | [WORKLOADS]                                                                                     |
| :-----: | :----------- | :---------------------------------------------------------------------------------------------- |
|  [01]   | Mesh         | Overlapping, coplanar and sliver CSG; decimation to 5,000 triangles; 10 / 200 section planes    |
|  [02]   | Proximity    | BVH construction, coherent and shuffled ray hits, rigid ICP, sparse and dense clustered clashes |
|  [03]   | Planar       | Acute-corner offsets, triangulation with nested holes                                           |
|  [04]   | Implicit     | SDF sampling and dual contouring                                                                |
|  [05]   | Form finding | Cable-net relaxation against an independently generated equilibrium                             |

[SCALES]:
- Mesh: 972 / 49,152 triangles; 50,000 triangles
- Proximity: 256 / 16,384 boxes; 1,000 / 100,000 rays; 5,000 / 100,000 points; 512 / 8,192 boxes
- Planar: 100 / 10,000 vertices; 9 / 144 islands
- Implicit: 32³ / 128³
- Form finding: 500 / 10,000 nodes

CSG checks watertight Euler characteristic, analytic volume and surface area. Plane sections check closed-loop endpoints, lengths and analytic radii. BVH checks all leaf identities and bounds, and rays check hit IDs, points, normals and times against the grid fixture. ICP checks recovery of a known translation and rotation; clashes check pair identities and penetration depths. Constrained triangulation checks analytic area, Euler face count and site ownership. Cable-net relaxation checks the prescribed equilibrium, free-node residuals, support reactions and member lengths and forces.

Allocation gate permits at most 2 fixed batch buffers and no reallocations, as the public ray API returns allocated vectors and exposes no allocation-free single-query result. Moving allocator exposes repeated result-buffer growth in place of counting it as zero allocations per ray. Failures of this bound are production allocation defects, not a reason to raise the benchmark budget.

`nx bench rasm_bench_geometry -c heap` measures DHAT peak bytes (heap high-water marks, not RSS) against its own baseline, and `-c update-heap` records that baseline.

`rasm-implicit-modeling` exposes `Octree::walk_dual()` through `mesh`; it has no Marching Cubes entry point. The octree mesh must meet the analytic unit sphere's area and volume bounds at both resolutions; the benchmark does not derive a permissive oracle from the generated mesh itself.
