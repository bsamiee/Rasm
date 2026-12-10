# [TENSORS]

Covers tensor kernels and machine learning passes.

## [01]-[TENSOR_OPERATIONS]

`MetalPerformancePrimitives` operations run inside compute kernels, on neural accelerators where a GPU has them. Extents, strides, and slice origins list the innermost dimension first, columns before rows for a row-major matrix:

```metal
using Matrix = tensor<device float, dextents<int, 2>>;

[[kernel]] void
multiply(Matrix left [[buffer(0)]], Matrix right [[buffer(1)]], Matrix product [[buffer(2)]], uint2 tile [[threadgroup_position_in_grid]]) {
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

- Rows listed before columns give wrong products with no validation message
- `matmul2d_descriptor::mode::multiply_accumulate` adds into the destination, which the default mode overwrites
- `run` takes slices by reference, so each slice is a local
- Hosts launch one threadgroup per output block, `x` over columns and `y` over rows, rounded up
- `execution_simdgroups<N>` requires `N * threadExecutionWidth` threads per threadgroup, and cooperative tensors need `requiredThreadsPerThreadgroup`
- Kernels address elements as `t[column, row]` and query column count via `t.get_extent(0)`
- Argument tables bind `tensor.gpuResourceID` through `setResource:atBufferIndex:`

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
