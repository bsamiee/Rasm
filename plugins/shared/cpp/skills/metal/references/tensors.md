# [TENSORS]

Covers `MetalPerformancePrimitives` tensor operations, `MTLTensorExtents` ordering, `metal-package-builder`, and `MTL4MachineLearningCommandEncoder` passes.

## [01]-[TENSOR_OPERATIONS]

`MetalPerformancePrimitives` tensor operations run inside compute kernels on GPUs with or without dedicated neural accelerators. Extents, strides, and slice origins list the innermost dimension first, columns before rows for a row-major matrix:

```metal
using Matrix = tensor<device float, dextents<int, 2>>;

[[kernel]] void multiply(Matrix left [[buffer(0)]], Matrix right [[buffer(1)]],
                         Matrix product [[buffer(2)]], uint2 tile [[threadgroup_position_in_grid]]) {
    constexpr int rows = 16;
    constexpr int columns = 32;
    mpp::tensor_ops::matmul2d<mpp::tensor_ops::matmul2d_descriptor(rows, columns),
                              execution_simdgroups<4>> operation;
    const int2 origin = int2(tile) * int2(columns, rows);
    auto band = left.slice(0, origin.y);
    auto strip = right.slice(origin.x, 0);
    auto block = product.slice(origin.x, origin.y);
    operation.run(band, strip, block);
}
```

Hosts view a row-major buffer as an `MTLTensor` in the same innermost-first dimension order:

```objcpp
auto make_row_major_tensor(id<MTLBuffer> buffer, NSInteger rows, NSInteger columns, NSError** error) -> id<MTLTensor> {
    NSInteger const extents[] = {columns, rows};
    NSInteger const strides[] = {1, columns};
    MTLTensorDescriptor* const descriptor = [MTLTensorDescriptor new];
    descriptor.dataType = MTLTensorDataTypeFloat32;
    descriptor.strides = [[MTLTensorExtents alloc] initWithRank:2 values:strides];
    if (MTLTensorExtents* const dimensions = [[MTLTensorExtents alloc] initWithRank:2 values:extents]) {
        descriptor.dimensions = dimensions;
    }
    return [buffer newTensorWithDescriptor:descriptor offset:0 error:error];
}
```

- Listing rows before columns compiles and runs to silent wrong products, with zero validation diagnostics
- Default `matmul2d_descriptor` mode overwrites the destination; pass `multiply_accumulate` to accumulate into existing values
- `operation.run(...)` requires slice objects bound to local variables (`auto band = ...`), rejecting temporary expressions
- Launch one threadgroup per output block (`x` over columns, `y` over rows, rounded up) so slices match tensor extents cleanly
- `execution_simdgroups<N>` requires `N * threadExecutionWidth` threads per threadgroup, and cooperative tensors need `requiredThreadsPerThreadgroup`
- Kernels address elements as `t[column, row]` and query column count via `t.get_extent(0)`
- Argument tables bind tensors via `setResource:atBufferIndex:` using `tensor.gpuResourceID` (and require residency via `MTLResidencySet`)

## [02]-[MACHINE_LEARNING_PASSES]

Core ML models execute directly inside `MTL4MachineLearningCommandEncoder` passes between compute and render work:
1. Convert: `xcrun metal-package-builder <name>.mlpackage -ml --mtargetos macos27.0 -o <name>.mtlpackage`
2. Load the compiled package URL via `newLibraryWithURL:error:`, selecting its `main` function
3. Build an `MTL4MachineLearningPipelineState` requesting `MTL4ShaderReflectionBindingInfo` and call `setInputDimensions:atBufferIndex:` on inputs
4. Read `name`, `index`, `dimensions`, and `tensorDataType` from `reflection` bindings (outputs take their operation name)
5. Allocate tensors with `MTLTensorUsageMachineLearning`, bind at their indices, and add every tensor to a committed `MTLResidencySet`
6. Allocate an `MTLHeapTypePlacement` heap of at least `intermediatesHeapSize` bytes and add it to the residency set
7. Encode `dispatchNetworkWithIntermediatesHeap:` on `machineLearningCommandEncoder`, fenced by `MTLStageMachineLearning` barriers

- Reflection binding dimensions list innermost axes first: a `(2, 3)` model tensor reports `[3, 2]`
- Missing tensor bindings or default compute-only `MTLTensorUsage` abort the process at dispatch even without validation layers

When downloaded Metal toolchains lack a co-located `XcodeDefault.xctoolchain` and `metal-package-builder` fails with `could not find coremlcompiler`, pair both toolchains under a temporary link folder:

```bash
builder="$(xcrun -f metal-package-builder)"
mkdir -p <dir>/Metal.xctoolchain/usr/bin
cp "$builder" <dir>/Metal.xctoolchain/usr/bin/
ln -s "${builder%/usr/bin/*}/System" <dir>/Metal.xctoolchain/System
ln -s "$(xcode-select -p)/Toolchains/XcodeDefault.xctoolchain" <dir>/XcodeDefault.xctoolchain
<dir>/Metal.xctoolchain/usr/bin/metal-package-builder <name>.mlpackage -ml --mtargetos macos27.0 -o <name>.mtlpackage
```
