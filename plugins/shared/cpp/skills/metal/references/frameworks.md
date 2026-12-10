# [FRAMEWORKS]

Covers Apple frameworks running Metal work.

## [01]-[MPS]

`MPSImage` wrappers around one texture compare equal through `isEqual:` while hashing separately through `NSObject`'s pointer hash:
- Hash containers keyed by `MPSImage` (`NSSet`, Swift `Set`) retain duplicate wrappers or fail membership checks
- `removeObject:` on an array removes every wrapper sharing the underlying texture
- Track wrappers by pointer identity (`NSPointerFunctionsObjectPointerPersonality`, `removeObjectIdenticalTo:`, Swift `ObjectIdentifier`)

`MPSCommandBuffer` methods may commit the wrapped command buffer and allocate another. Read `rootCommandBuffer` after encoding to wait on the active submission rather than holding an earlier reference.

## [02]-[MPSGRAPH]

`MPSGraph` padding modes terminate the process without errors past these undocumented width bounds:

| [INDEX] | [MODE]                            | [ACCEPTED_WIDTH]     |
| :-----: | :-------------------------------- | :------------------- |
|  [01]   | `Constant`, `ClampToEdge`, `Zero` | Any                  |
|  [02]   | `Reflect`                         | Below an axis length |
|  [03]   | `Symmetric`                       | Up to an axis length |
|  [04]   | `Periodic`, `AntiPeriodic`        | None                 |

- Express periodic padding via `concatTensors:dimension:name:` over sliced views
- `runAsyncWithMTL4CommandQueue:` runs graphs or executables on a Metal 4 queue; no API encodes an `MPSGraph` into an `MTL4CommandBuffer` directly

## [03]-[METALFX]

`MTL4FX*` protocols compile through `MTL4Compiler` and encode into `MTL4CommandBuffer`:

| [INDEX] | [PROTOCOL]                     | [FACTORY_METHOD_WITH_COMPILER]                  | [ROLE]                                    |
| :-----: | :----------------------------- | :---------------------------------------------- | :---------------------------------------- |
|  [01]   | `MTL4FXSpatialScaler`          | `newSpatialScalerWithDevice:compiler:`          | Single-frame spatial upscaling            |
|  [02]   | `MTL4FXTemporalScaler`         | `newTemporalScalerWithDevice:compiler:`         | Motion-compensated temporal upscaling     |
|  [03]   | `MTL4FXTemporalDenoisedScaler` | `newTemporalDenoisedScalerWithDevice:compiler:` | Joint ray-traced denoising and upscaling  |
|  [04]   | `MTL4FXFrameInterpolator`      | `newFrameInterpolatorWithDevice:compiler:`      | Optical-flow intermediate frame synthesis |

Temporal and denoised scaler defaults and conventions:

| [INDEX] | [PROPERTY]                                 | [DEFAULT]                               | [CONVENTION]                                   |
| :-----: | :----------------------------------------- | :-------------------------------------- | :--------------------------------------------- |
|  [01]   | `motionVectorScaleX`, `motionVectorScaleY` | Negative `inputWidth` and `inputHeight` | `1` for pixel vectors toward an earlier sample |
|  [02]   | `depthReversed`                            | `YES`                                   | `NO` when `0` represents the near plane        |
|  [03]   | `jitterOffsetX`, `jitterOffsetY`           | `0.0`                                   | Halton(2, 3) sequence in `[-0.5, +0.5)`        |

- `+[<descriptor> supportsMetal4FX:]` answers whether `new*WithDevice:compiler:` can build a scaler
- `newTemporalScalerWithDevice:` returns `nil` with no error past `supportedInputContentMaxScaleForDevice:`
- Projection matrices take the same jitter as `jitterOffsetX` and `jitterOffsetY`

## [04]-[CORE_IMAGE_AND_SWIFTUI]

Core Image `[[stitchable]]` kernels and SwiftUI `[[stitchable]]` shaders live in separate `.metallib` targets because `-fcikernel` breaks SwiftUI and Core Image `[[stitchable]]` linkage fails without `-framework CoreImage`:

```bash
xcrun -sdk macosx metal --config <dir>/metal.cfg -mmacosx-version-min=27.0 -framework CoreImage <ci_kernels>.metal -o <ci>.metallib
xcrun -sdk macosx metal --config <dir>/metal.cfg -mmacosx-version-min=27.0 <ui_effects>.metal -o <ui>.metallib
```

- Core Image `[[stitchable]]` functions sit inside `extern "C"` and `namespace coreimage`, linking `-framework CoreImage` for `sampler` members
- `-fcikernel` builds legacy Core Image kernels that `kernelWithFunctionName:fromMetalLibraryData:error:` rejects for `[[stitchable]]` functions
- `CIContext` takes an `MTLCommandQueue`, and one `MTLSharedEvent` orders its work against Metal 4 passes:

```objcpp
auto render(CIContext* context, CIImage* image, id<MTLTexture> target, id<MTLCommandBuffer> commands, NSError** error) -> CIRenderTask* {
    CIRenderDestination* const destination = [[CIRenderDestination alloc] initWithMTLTexture:target commandBuffer:commands];
    destination.flipped = YES;
    return [context startTaskToRender:image toDestination:destination error:error];
}
```

- `flipped` writes rows top first, the origin Metal textures read
- Hosts signal `<ticket>` on the Metal 4 queue, encode `encodeWaitForEvent:value:`, `render`, and `encodeSignalEvent:value:`, then commit
- Metal 4 passes reading the result follow `waitForEvent:value:` of the signaled value
- Destinations made with a nil `commandBuffer` render from buffers Core Image commits itself, ahead of a wait encoded in an uncommitted buffer
- `kCIContextCacheIntermediates: @NO` frees intermediates after each render, and `kCIContextCVMetalTextureCache` shares a host's texture cache
