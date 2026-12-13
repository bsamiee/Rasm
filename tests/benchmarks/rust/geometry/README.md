# [RASM_BENCH_GEOMETRY]

Criterion, moving-allocation/DHAT, process-counter, and Tango targets share 31 workload definitions and independent geometric checks. Fixture construction and correctness checks run outside measurements. Criterion and process counters exclude result destruction; the Tango sampler and allocation target include it, the latter to verify that no heap storage remains live.

| [INDEX] | [DOMAIN]     | [SCALES]                                                                            | [WORKLOADS]                                                                                     |
| :-----: | :----------- | :---------------------------------------------------------------------------------- | :---------------------------------------------------------------------------------------------- |
|  [01]   | Mesh         | 972 / 49,152 triangles; 50,000 triangles                                            | Overlapping, coplanar and sliver CSG; decimation to 5,000 triangles; 10 / 200 section planes    |
|  [02]   | Proximity    | 256 / 16,384 boxes; 1,000 / 100,000 rays; 5,000 / 100,000 points; 512 / 8,192 boxes | BVH construction, coherent and shuffled ray hits, rigid ICP, sparse and dense clustered clashes |
|  [03]   | Planar       | 100 / 10,000 vertices; 9 / 144 islands                                              | Acute-corner offsets, triangulation with nested holes                                           |
|  [04]   | Implicit     | 32³ / 128³                                                                          | SDF sampling and dual contouring                                                                |
|  [05]   | Form finding | 500 / 10,000 nodes                                                                  | Cable-net relaxation against an independently generated equilibrium                             |

CSG checks watertight Euler characteristic, analytic volume and surface area. Plane sections check closed-loop endpoints, lengths and analytic radii. BVH checks all leaf identities and bounds, and rays check hit IDs, points, normals and times against the grid fixture. ICP checks recovery of a known translation and rotation; clashes check pair identities and penetration depths. Constrained triangulation checks analytic area, Euler face count and site ownership. Cable-net relaxation checks the prescribed equilibrium, free-node residuals, support reactions and member lengths and forces.

The allocation gate permits at most two fixed batch buffers and no reallocations; the public ray API returns allocated vectors and does not expose an allocation-free single-query result. The moving allocator exposes repeated result-buffer growth rather than counting it as zero allocations per ray. A failure of this bound is a production allocation defect, not a reason to increase the benchmark budget.

`rasm-implicit-modeling` exposes `Octree::walk_dual()` through `mesh`; it has no Marching Cubes entry point. The octree mesh must meet the analytic unit sphere's area and volume bounds at both resolutions; the benchmark does not derive a permissive oracle from the generated mesh itself.
