# [RASM_BENCH_INTERCHANGE]

The Criterion, moving-allocation, process-counter, and Tango targets use the same scales and compact/complex fixture pairs.

| Domain | Scales | Compact | Complex |
| --- | --- | --- | --- |
| IFCX | 1,000 / 100,000 nodes | Shallow spatial hierarchy and ASCII labels | Deep inverse references and Unicode escape sequences |
| DWG | 500 / 25,000 entities | Lines, arcs, blocks and paper/model layouts | Rational spline tessellation in mixed drawings and blocks |
| BCF | 10 / 500 topics | Compressed archives with perspective cameras | Orthogonal and perspective cameras with clipping planes |

IFCX parse, spatial resolution, and edit round-trip verify exact node counts, GUID digests, containment and changed attributes. DWG verifies entity counts, decoded geometry, projected bounds and paper-space viewport expansion. BCF verifies topic, viewpoint and component GUIDs, camera transforms and clipping planes.

The forced-moving allocator records allocation requests, bytes, peak bytes, reallocations and retained bytes. Nx uses the allocation series as ceilings and rejects retained bytes. This exposes buffer growth that an allocator can otherwise satisfy in place.

`rasm_ifc::read` decodes IFCX JSON, not STEP/EXPRESS. The benchmark uses the public IFCX parser and composition API; STEP parsing requires an implementation in the library before a benchmark can measure it.
