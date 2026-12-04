# [TENSORS]

## [01]-[TENSOR_OPERATIONS]

`MetalPerformancePrimitives` tensor operations run inside a kernel, on GPUs without neural accelerators too. Extents, strides, and slice origins list the innermost dimension first, so a row-major matrix lists columns before rows:

```metal
#include <metal_stdlib>
#include <metal_tensor>
#include <MetalPerformancePrimitives/MetalPerformancePrimitives.h>

using namespace metal;
using namespace mpp::tensor_ops;

using Matrix = tensor<device float, dextents<int, 2>>;

[[kernel]] void multiply(
    Matrix left [[buffer(0)]],
    Matrix right [[buffer(1)]],
    Matrix product [[buffer(2)]],
    uint2 tile [[threadgroup_position_in_grid]]
)
{
    constexpr int rows = 16;
    constexpr int columns = 32;
    matmul2d<matmul2d_descriptor(rows, columns), execution_simdgroups<4>> operation;
    const int2 origin = int2(tile) * int2(columns, rows);
    auto band = left.slice(0, origin.y);
    auto strip = right.slice(origin.x, 0);
    auto block = product.slice(origin.x, origin.y);
    operation.run(band, strip, block);
}
```

Hosts view a row-major buffer as a tensor in the same order:

```objc
#import <Metal/Metal.h>

inline id<MTLTensor> matrix(id<MTLBuffer> buffer, NSInteger rows, NSInteger columns, NSError** error)
{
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

- Rows listed first compile and run to wrong products, and no layer reports them
- Default mode overwrites its destination, and mode `multiply_accumulate` adds to it
- `run` takes slices bound to locals, as a temporary fails to compile
- Grids hold one threadgroup per product block, x over columns and y over rows, rounded up, as slices check edges against their source's extents
- Threadgroups hold the `N` SIMD-groups of `execution_simdgroups<N>`, 32 threads each on Apple GPUs, and fewer give wrong products
- `requiredThreadsPerThreadgroup` of a pipeline descriptor makes API Validation check that count, and pipelines using cooperative tensors require it
- `[[required_threads_per_threadgroup]]` caps `maxTotalThreadsPerThreadgroup` alone, and stops no smaller dispatch
- Kernels address an element as `t[column, row]` and read extents as `t.get_extent(0)` for columns
- Argument tables bind a tensor with `setResource:atBufferIndex:` on its `gpuResourceID`, as `MTLComputeCommandEncoder` declares no tensor binding
- Residency sets hold each tensor beside its buffer, as Shader Validation reports a tensor of a resident buffer nonresident and reads 0 through it

## [02]-[MACHINE_LEARNING_PASSES]

Core ML programs run between other Metal 4 passes:
1. Convert: `xcrun metal-package-builder <name>.mlpackage -ml --mtargetos macos27.0 -o <name>.mtlpackage`
2. Load that package folder with `newLibraryWithURL:error:`, its one function named `main`
3. Create an `MTL4MachineLearningPipelineState` through `MTL4Compiler`, `shaderReflection` set to `MTL4ShaderReflectionBindingInfo`, `setInputDimensions:atBufferIndex:` for each dynamic input
4. Read `name`, `index`, `dimensions`, and `tensorDataType` of each `reflection` binding: inputs keep the model's input names, outputs the name of their operation
5. Create each tensor in those dimensions with `MTLTensorUsageMachineLearning`, bind it at its index, and add it to a residency set
6. Create an `MTLHeapTypePlacement` heap of `intermediatesHeapSize` or more and add it to the residency set
7. Encode `setPipelineState:`, `setArgumentTable:`, and `dispatchNetworkWithIntermediatesHeap:` on `machineLearningCommandEncoder`, ordered by `MTLStageMachineLearning` barriers

- Binding dimensions list the innermost dimension first, as a model input of shape `(2, 3)` reports `[3, 2]`
- `reflection` is nil without step 3's `shaderReflection`, and a dispatch with no tensor bound ends its process under API Validation
- Tensors of default `usage` (compute and render) end the process at dispatch, with validation or without it

Step 1 answers `could not find coremlcompiler` where its Metal toolchain was downloaded, as no `XcodeDefault.xctoolchain` sits beside it. A copy of the tool in a folder holding both runs:

```bash
builder="$(xcrun -f metal-package-builder)"
mkdir -p <dir>/Metal.xctoolchain/usr/bin
cp "$builder" <dir>/Metal.xctoolchain/usr/bin/
ln -s "${builder%/usr/bin/*}/System" <dir>/Metal.xctoolchain/System
ln -s "$(xcode-select -p)/Toolchains/XcodeDefault.xctoolchain" <dir>/XcodeDefault.xctoolchain
<dir>/Metal.xctoolchain/usr/bin/metal-package-builder <name>.mlpackage -ml --mtargetos macos27.0 -o <name>.mtlpackage
```
