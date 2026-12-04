# [FRAMEWORKS]

## [01]-[MPSGRAPH]

Padding modes refuse by process abort where `MPSGraph` documents no limit:

| [INDEX] | [MODE]                            | [ACCEPTED_WIDTH]     |
| :-----: | :-------------------------------- | :------------------- |
|  [01]   | `Constant`, `ClampToEdge`, `Zero` | Any                  |
|  [02]   | `Reflect`                         | Below an axis length |
|  [03]   | `Symmetric`                       | Up to an axis length |
|  [04]   | `Periodic`, `AntiPeriodic`        | None                 |

- Periodic padding takes `concatTensors:dimension:name:` over slices
- `encodeToCommandBuffer:` can commit the buffer its `MPSCommandBuffer` wraps and continue on another
- Handlers, GPU times, and errors of a buffer read before that call cover its committed part, and `rootCommandBuffer` read after it the rest
- Results and graph hold GPU memory until released, and `MPSCommandBuffer.heapProvider` receives part of a run's allocations
- `MPSGraphExecutable` compiled with a -1 dimension accepts another size at run time
- `runWithMTL4CommandQueue:` runs an executable on a Metal 4 queue, and no call encodes a graph into an `MTL4CommandBuffer`

## [02]-[METALFX]

Temporal scaler properties start at conventions a renderer rarely has:

| [INDEX] | [PROPERTY]                                 | [DEFAULT]                               | [CONVENTION]                                   |
| :-----: | :----------------------------------------- | :-------------------------------------- | :--------------------------------------------- |
|  [01]   | `motionVectorScaleX`, `motionVectorScaleY` | Negative `inputWidth` and `inputHeight` | 1 for pixel vectors toward an earlier position |
|  [02]   | `depthReversed`                            | YES                                     | NO where 0 is nearest                          |

- `newTemporalScalerWithDevice:` answers nil, with no error, past `supportedInputContentMaxScaleForDevice:`
- Output is a private texture with `outputTextureUsage`
- `requiresSynchronousInitialization` defaults to NO, so early frames run an interim scaler, which a timing excludes
- Denoised scaler accepts equal input and output size
- Metal 4 forms come from `newTemporalScalerWithDevice:compiler:`, where `supportsMetal4FX:` answers YES

## [03]-[CORE_IMAGE]

Core Image kernels compile as `[[stitchable]]` functions, linked against Core Image alone:

```bash
xcrun -sdk macosx metal -std=metal4.1 -framework CoreImage <name>.metal -o <name>.metallib
```

- Without `-framework CoreImage` a link fails on undefined symbols
- `-fcikernel` builds a library that `kernelWithFunctionName:fromMetalLibraryData:error:` refuses for a `[[stitchable]]` function
