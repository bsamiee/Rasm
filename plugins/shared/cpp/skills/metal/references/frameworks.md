# [FRAMEWORKS]

## [01]-[MPS]

`MPSImage` wrappers of one texture compare equal through its `isEqual:` override and hash apart through `NSObject`'s `hash`:
- Hash containers keyed by `MPSImage` (`NSSet`, Swift `Set`) keep some wrappers of one texture and drop others
- `removeObject:` of an array removes every wrapper of that texture
- Containers tracking wrappers key by identity: `NSPointerFunctionsObjectPointerPersonality`, `removeObjectIdenticalTo:`, Swift `ObjectIdentifier`

`MPSCommandBuffer` methods can commit the wrapped command buffer and continue on another. `rootCommandBuffer` read after encoding names the one to wait on, and a reference held from before names an earlier one.

## [02]-[MPSGRAPH]

Padding modes end the process past these widths, which `MPSGraph` documents nowhere:

| [INDEX] | [MODE]                            | [ACCEPTED_WIDTH]     |
| :-----: | :-------------------------------- | :------------------- |
|  [01]   | `Constant`, `ClampToEdge`, `Zero` | Any                  |
|  [02]   | `Reflect`                         | Below an axis length |
|  [03]   | `Symmetric`                       | Up to an axis length |
|  [04]   | `Periodic`, `AntiPeriodic`        | None                 |

- Periodic padding takes `concatTensors:dimension:name:` over slices
- `runAsyncWithMTL4CommandQueue:` runs a graph or an executable on a Metal 4 queue, and no method encodes a graph into an `MTL4CommandBuffer`

## [03]-[METALFX]

Temporal scaler properties default to these values:

| [INDEX] | [PROPERTY]                                 | [DEFAULT]                               | [CONVENTION]                                   |
| :-----: | :----------------------------------------- | :-------------------------------------- | :--------------------------------------------- |
|  [01]   | `motionVectorScaleX`, `motionVectorScaleY` | Negative `inputWidth` and `inputHeight` | 1 for pixel vectors toward an earlier position |
|  [02]   | `depthReversed`                            | YES                                     | NO where 0 is nearest                          |

- `newTemporalScalerWithDevice:` answers nil with no error past `supportedInputContentMaxScaleForDevice:`
- Metal 4 scalers come from `newTemporalScalerWithDevice:compiler:` where `supportsMetal4FX:` answers YES, and encode into an `MTL4CommandBuffer`

## [04]-[CORE_IMAGE]

Core Image kernels compile as `[[stitchable]]` functions inside `extern "C"` and `namespace coreimage`:

```bash
xcrun -sdk macosx metal -std=metal4.1 -mmacosx-version-min=27.0 -framework CoreImage <name>.metal -o <name>.metallib
```

- `-framework CoreImage` links `sampler` members (`sample`, `transform`), and a kernel calling none links without it
- `-fcikernel` builds a library that `kernelWithFunctionName:fromMetalLibraryData:error:` refuses for a `[[stitchable]]` function
