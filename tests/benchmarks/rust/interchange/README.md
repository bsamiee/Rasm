# [RASM_BENCH_INTERCHANGE]

The Criterion, moving-allocation, process-counter, and Tango targets use the same scales and compact/complex fixture pairs.

| [INDEX] | [DOMAIN] | [SCALES]              | [COMPACT]                                    | [COMPLEX]                                                 |
| :-----: | :------- | :-------------------- | :------------------------------------------- | :-------------------------------------------------------- |
|  [01]   | IFCX     | 1,000 / 100,000 nodes | Shallow spatial hierarchy and ASCII labels   | Deep inverse references and Unicode escape sequences      |
|  [02]   | DWG      | 500 / 25,000 entities | Lines, arcs, blocks and paper/model layouts  | Rational spline tessellation in mixed drawings and blocks |
|  [03]   | BCF      | 10 / 500 topics       | Compressed archives with perspective cameras | Orthogonal and perspective cameras with clipping planes   |

IFCX parse, spatial resolution, and edit round-trip verify a digest of node identities, classifications, labels, and child mappings, including exact spatial relation endpoints and inverse ancestry. DWG verifies entity counts, decoded control geometry, projected stroke types and bounds, and the paper-space viewport transform and clip. BCF verifies topic metadata, viewpoint and component GUIDs, camera orientation and projection, and normalized clipping planes. Expected digests come from the schedules and their analytical geometry, not a previous parser run; the same fixtures and checks apply to all four targets.

The forced-moving allocator records allocation requests, bytes, peak bytes, reallocations and retained bytes. Nx uses the allocation series as ceilings and rejects retained bytes. This exposes buffer growth that an allocator can otherwise satisfy in place.

`rasm_ifc::read` decodes IFCX JSON, not STEP/EXPRESS. The benchmark uses the public IFCX parser and composition API; STEP parsing requires an implementation in the library before a benchmark can measure it.
