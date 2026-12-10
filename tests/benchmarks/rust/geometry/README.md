# [RASM_BENCH_GEOMETRY]

Criterion, moving-allocation/DHAT, process-counter, and Tango targets share fixture definitions and independent geometric checks.

| Domain | Scales | Workloads |
| --- | --- | --- |
| Mesh | 972 / 49,152 triangles; 50,000 triangles | Overlapping, coplanar and sliver CSG; decimation to 5,000 triangles; 10 / 200 section planes |
| Proximity | 256 / 16,384 boxes; 1,000 / 100,000 rays; 5,000 / 100,000 points | BVH construction, coherent and shuffled ray hits, ICP, sparse and clustered broadphase |
| Planar | 100 / 10,000 vertices; 9 / 144 islands | Acute-corner offsets, triangulation with nested holes |
| Implicit | 32³ / 128³ | SDF sampling and dual contouring |
| Form finding | 500 / 10,000 nodes | Cable-net relaxation against an independently generated equilibrium |

CSG checks watertight Euler characteristic, analytic volume and surface area. Ray checks compare hit IDs and times against the grid fixture. The allocation gate permits at most two fixed batch buffers and no reallocations; the public ray API returns allocated vectors and does not expose an allocation-free single-query result. The moving allocator exposes repeated result-buffer growth rather than counting it as zero allocations per ray.

`rasm-implicit-modeling` exposes `Octree::walk_dual()` through `mesh`; it has no Marching Cubes entry point.
