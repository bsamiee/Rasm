# [TENSORS]

## [01]-[TENSOR_OPERATIONS]

Choose Metal Performance Primitives for a cooperative operation inside a kernel. Use a machine learning pass for a separately compiled model. Extents, element strides, and slice origins list the innermost dimension first, so row-major matrices list columns before rows.

```metal
#include <MetalPerformancePrimitives/MetalPerformancePrimitives.h>

using namespace metal;

[[kernel]] void multiply(tensor<device float, dextents<int, 2>> left [[buffer(0)]],
                         tensor<device float, dextents<int, 2>> right [[buffer(1)]],
                         tensor<device float, dextents<int, 2>> product [[buffer(2)]],
                         uint2 tile [[threadgroup_position_in_grid]]) {
    constexpr auto shape = mpp::tensor_ops::matmul2d_descriptor(16, 32);
    const int2 origin = int2(tile) * int2(shape.n, shape.m);
    auto band = left.slice(0, origin.y);
    auto strip = right.slice(origin.x, 0);
    auto block = product.slice(origin.x, origin.y);
    mpp::tensor_ops::matmul2d<shape, execution_simdgroups<4>>{}.run(band, strip, block);
}
```

Hosts view a row-major buffer as an `MTLTensor` in the same innermost-first dimension order:

```objcpp
auto make_row_major_tensor(id<MTLBuffer> buffer, NSInteger rows, NSInteger columns, NSError** error) -> id<MTLTensor> {
    const NSInteger extents[] = {columns, rows};
    const NSInteger strides[] = {1, columns};
    MTLTensorDescriptor* const descriptor = [MTLTensorDescriptor new];
    descriptor.dataType = MTLTensorDataTypeFloat32;
    descriptor.dimensions = [[MTLTensorExtents alloc] initWithRank:2 values:extents];
    descriptor.strides = [[MTLTensorExtents alloc] initWithRank:2 values:strides];
    return [buffer newTensorWithDescriptor:descriptor offset:0 error:error];
}
```

- Use static slices when every tile fits, and dynamic slices for incomplete edge tiles
- `matmul2d_descriptor::mode::multiply_accumulate` adds into the destination, which the default mode overwrites
- Pass slice locals to `run`, which takes operands by reference
- Dispatch full threadgroups over `ceil(columns / shape.n)` by `ceil(rows / shape.m)` output tiles
- Derive `execution_simdgroups<N>` geometry from `N * threadExecutionWidth` and any `requiredThreadsPerThreadgroup` constraint
- Kernels address elements as `t[column, row]` and query column count via `t.get_extent(0)`
- Bind the tensor's `gpuResourceID` with `setResource:atBufferIndex:`
- Make the tensor and its backing buffers resident, including auxiliary-plane buffers

Keep consecutive cooperative operations in registers while their layouts are compatible. Use `is_compatible_as_left_input` or `is_compatible_as_right_input` before reusing a tiled result as an operand, and use a scratch store and reload when the handoff fails.

- Keep row reductions within one SIMD-group and use `map_iterator` when `is_iterator_compatible` accepts the pair
- Choose linear layout for whole-row input or output. Use automatic layout for repeated accumulation to skip a conversion at each `run`

## [02]-[PLANES_AND_TRANSFERS]

For buffer-backed block scaling, supply an `MTLTensorBufferAttachments` entry for each data and auxiliary plane to `newTensorWithDescriptor:attachments:error:`. Match `tensor_blockwise` tags to the host plane indices, types, and block dimensions.

- Packed integer and narrow Metal float data formats require an innermost extent divisible by 32 and outer strides aligned to 128 bytes
- Express outer strides in elements and apply alignment to their byte representation, accounting for sub-byte packing
- Auxiliary planes index data blocks. Divide each data axis by its block factor to derive the corresponding plane extent
- Pass origins and extents in coordinates of the selected plane to plane-aware blits and shared-storage CPU accessors
- Align the innermost copy origin and length to whole bytes for packed elements
- Use native tensor blits to reshape disjoint equal-element-count slices with the same scalar format
- Track the shared buffer region for an exposed plane, using the full backing range when strides or offsets are opaque

## [03]-[MACHINE_LEARNING_PASSES]

Encode a Core ML model with `MTL4MachineLearningCommandEncoder` between compute and render passes.

1. Convert the model with `xcrun metal-package-builder "$model" -ml --mtargetos "$target_os" -o "$package"`
2. Load the `.mtlpackage` with `newLibraryWithURL:error:` and describe its exported function (typically `main`) with `MTL4LibraryFunctionDescriptor`
3. Read inputs from `reflectionForFunctionWithName:` and specialize dynamic dimensions at their reflected buffer indices
4. Request `MTL4ShaderReflectionBindingInfo` and create a pipeline with `newMachineLearningPipelineStateWithDescriptor:error:`
5. Allocate tensors with `MTLTensorUsageMachineLearning` using reflected dimensions, formats, and auxiliary-plane roles. Bind by reflected index
6. Allocate an `MTLHeapTypePlacement` heap of at least `intermediatesHeapSize` and make it resident with the tensors
7. Bind the pipeline and argument table, then call `dispatchNetworkWithIntermediatesHeap:`

Cache pipelines by concrete input shape and synchronize dependent passes against `MTLStageMachineLearning`. Reuse a placement heap after its dispatch completes, or order aliased memory accesses when sharing it.

ML buffer views start at byte offset zero. Align the second dimension's stride to 64 bytes or the stronger packed-format requirement. Derive each higher stride from the preceding stride and extent.
