# [TENSORS]

## [01]-[TENSOR_OPERATIONS]

`MetalPerformancePrimitives` tensor operations run inside a kernel, on GPUs without neural accelerators as well. Extents and slice origins list columns first:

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
    constexpr int columns = 16;
    constexpr auto descriptor = matmul2d_descriptor(rows, columns, static_cast<int>(dynamic_extent));
    matmul2d<descriptor, execution_simdgroups<4>> operation;
    const int2 origin = int2(tile) * int2(columns, rows);
    auto rowsOfLeft = left.slice(0, origin.y);
    auto columnsOfRight = right.slice(origin.x, 0);
    auto block = product.slice(origin.x, origin.y);
    operation.run(rowsOfLeft, columnsOfRight, block);
}
```

- Default mode overwrites its destination, against the `C = A * B + C` of its header, and mode `multiply_accumulate` adds to it
- Header samples fail to compile and swap axes in their bounds test, so code starts from a compiled kernel
- Descriptor rows and columns divide by 8 and at least one of them by 16, and its third argument is an `int`, hence a cast of `dynamic_extent`
- Dispatches of `execution_simdgroups<N>` hold `N` SIMD-groups per threadgroup, any other count is undefined behavior
- `requiredThreadsPerThreadgroup` of a pipeline descriptor states that size, and API Validation checks dispatches against it alone
- `[[required_threads_per_threadgroup]]` caps `maxTotalThreadsPerThreadgroup` and stops no smaller dispatch, as that property stays 0
- Device and threadgroup results need a barrier of their thread scope before another thread reads them

## [02]-[TENSOR_RESOURCES]

Argument tables bind a tensor with `setResource:atBufferIndex:` on its `gpuResourceID`, and `MTLComputeCommandEncoder` has no tensor binding. `newTensorWithDescriptor:error:` refuses these with an `NSError`:
- `MTLTensorUsageMachineLearning` tensor over a buffer with `strides[1]` off 64-byte alignment
- `MTLTensorDataTypeInt4` with a first dimension not divisible by 32
- Multi-plane tensor with `MTLTensorUsageMachineLearning`

Default `usage` is render and compute, which a machine learning pass refuses by process abort.

## [03]-[MACHINE_LEARNING_PASSES]

Core ML networks run between other Metal 4 passes:
1. Convert: `xcrun metal-package-builder <name>.mlpackage -ml --mtargetos macos27.0 -o <name>.mtlpackage`
2. Load that package folder with `newLibraryWithURL:error:`, its one function named `main`
3. Create a `MTL4MachineLearningPipelineState`, `setInputDimensions:atBufferIndex:` given for each dynamic input
4. Read binding names, indices, and dimensions from `reflection`, with `shaderReflection` set, and match tensors by name
5. Create each tensor with `MTLTensorUsageMachineLearning`
6. Create an `MTLHeapTypePlacement` heap of `intermediatesHeapSize`, which API Validation alone enforces
7. Encode `dispatchNetworkWithIntermediatesHeap:` and order it with `MTLStageMachineLearning` barriers

- `could not find coremlcompiler` means its toolchain has no `XcodeDefault.xctoolchain` beside it, as a downloaded Metal toolchain has none
- Copy that tool into `<dir>/Metal.xctoolchain/usr/bin`, link its toolchain's other entries around it, and link `XcodeDefault.xctoolchain` in `<dir>`
- System picks GPU or Neural Engine per network, so a pass's time compares only with the same choice
