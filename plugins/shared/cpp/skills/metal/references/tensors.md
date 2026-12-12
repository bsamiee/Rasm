# [TENSORS]

## [01]-[TENSOR_OPERATIONS]

Metal Performance Primitives run cooperatively in compute kernels and can use GPU neural acceleration on supported devices. Extents, element strides, and slice origins list the innermost dimension first. For row-major matrices the first dimension is columns.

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

- Reversing dimensions swaps rows and columns; confirm with asymmetric rectangular matrices against a reference
- Use dynamic slices for edge tiles; static slice extents eliminate bounds checks when every tile fits
- `matmul2d_descriptor::mode::multiply_accumulate` adds into the destination, which the default mode overwrites
- Pass slice locals to `run`, which takes operands by reference
- Dispatch full threadgroups over `ceil(columns / shape.n)` by `ceil(rows / shape.m)` output tiles
- `execution_simdgroups<N>` needs `N * threadExecutionWidth` threads. Honor `requiredThreadsPerThreadgroup` when nonzero
- Kernels address elements as `t[column, row]` and query column count via `t.get_extent(0)`
- Bind the tensor's `gpuResourceID` with `setResource:atBufferIndex:`
- Make the tensor and its backing buffers resident, including auxiliary-plane buffers

For buffer-backed block scaling, supply an `MTLTensorBufferAttachments` entry for each data and auxiliary plane to `newTensorWithDescriptor:attachments:error:`. Match the shader's `tensor_blockwise` tags to the host plane indices, types, and block dimensions.

## [02]-[MACHINE_LEARNING_PASSES]

Encode a Core ML model with `MTL4MachineLearningCommandEncoder` between compute and render passes.

1. Convert the model with `xcrun metal-package-builder "$model" -ml --mtargetos "$target_os" -o "$package"`
2. Load the `.mtlpackage` with `newLibraryWithURL:error:` and describe its exported function (typically `main`) with `MTL4LibraryFunctionDescriptor`
3. Read inputs from `reflectionForFunctionWithName:` and apply dynamic shapes to their indices with `setInputDimensions:atBufferIndex:`
4. Request `MTL4ShaderReflectionBindingInfo` and create a pipeline with `newMachineLearningPipelineStateWithDescriptor:error:`
5. Allocate `MTLTensorUsageMachineLearning` tensors using reflected `MTLTensorBinding` dimensions and types. Bind by reflected index
6. Allocate an `MTLHeapTypePlacement` heap of at least `intermediatesHeapSize` and make it resident with the tensors
7. Bind the pipeline and argument table, then call `dispatchNetworkWithIntermediatesHeap:`

Cache pipelines by concrete input shape and synchronize dependent passes against `MTLStageMachineLearning`.

ML buffer views start at byte offset zero and align the second stride to 64 bytes. For higher ranks, each subsequent stride equals the previous stride multiplied by its extent.
