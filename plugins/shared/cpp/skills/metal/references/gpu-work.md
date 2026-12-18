# [GPU_WORK]

## [01]-[GENERATED_WORK]

- Use indirect arguments for a GPU-produced count or grid shared by one draw or dispatch
- Use an indirect command buffer when visible items choose different bindings or pipeline states, or when commands are reused across frames
- Bound the count and every written command slot by the allocation. Execute the generated range and reset slots that can survive a shorter result
- Match `MTLDispatchThreadsIndirectArguments` to `dispatchThreadsWithIndirectBuffer:` when the GPU also chooses the group shape
- Match `MTLDispatchThreadgroupsIndirectArguments` to `dispatchThreadgroupsWithIndirectBuffer:threadsPerThreadgroup:` when the host sets group shape
- Include the command range and the resources addressed by each command in the consumer's dependency and residency plan
- Use an object shader to cull or choose level of detail per cluster. Carry a bounded payload into mesh threadgroups that emit the surviving primitives
- Size object payload and mesh outputs from the primitive topology. Keep material or primitive identity available after compaction

## [02]-[ACCELERATION_STRUCTURES]

- Build primitive structures for reusable geometry and instance structures for placement, transforms and masks
- Allocate scratch from `accelerationStructureSizes:` for the operation. Register geometry reads, scratch and structure writes at `MTLStageAccelerationStructure`
- Refitting requires a refittable structure with compatible geometry. Rebuild when geometry membership changes or traversal degrades as objects move
- Compact stable geometry after the size query completes. Keep the source allocation alive through the copy and its earlier ray consumers
- Use triangle geometry for built-in triangle intersection and curve geometry for supported curves. Use a custom intersection function for bounding boxes
- Gate fragment and compute ray queries by their stage capabilities. Keep the ray's distance interval and query result in the caller's coordinate space

## [03]-[TILE_RENDERING]

- Keep transient depth, coverage and multisample color in memoryless attachments when all consumers are inside the render pass
- Resolve or store attachments needed by a later pass. Put tile-local lighting or compositing in tile shaders when imageblocks fit the tile memory budget
- Use raster order groups where fragments update per-pixel state in primitive order. Use a separate pass for algorithms with cross-tile dependencies
- Budget tile size from imageblock bytes per sample, sample count and threadgroup memory. Split the pass when the live attachment footprint limits overlap

## [04]-[SPARSE_STORAGE]

- Use placement sparse storage when a large virtual resource has a small active working set driven by view, level of detail or traversal
- Derive tile size, mip-tail handling and compatible placement page size from the resource and heap descriptors
- Keep mapped backing pages resident. Order mapping changes against `MTLStageResourceState` and retire a page after its last shader access
- Define how sampling an unmapped region resolves before streaming. A coarser resident mip can keep filtering continuous across missing tiles
