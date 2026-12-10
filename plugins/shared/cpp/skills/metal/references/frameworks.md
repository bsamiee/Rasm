# [FRAMEWORKS]

Covers MPS identity semantics, `MPSGraph` padding limits, all four `MTL4FX*` MetalFX protocols, SwiftUI vs Core Image shader isolation, and dual-queue Core Image synchronization with `MTLSharedEvent`.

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

MetalFX provides four `MTL4FX*` protocols compiling via `MTL4Compiler` and encoding directly into `MTL4CommandBuffer`:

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
|  [03]   | `jitterOffsetX`, `jitterOffsetY`           | `0.0`                                   | Subpixel Halton sequence in `[-0.5, +0.5)`     |

- Gate Metal 4 MetalFX usage with `+[Descriptor supportsMetal4FX:device]` before calling `new*WithDevice:compiler:`
- `newTemporalScalerWithDevice:` returns `nil` with no error past `supportedInputContentMaxScaleForDevice:`
- Drive `jitterOffsetX` / `jitterOffsetY` from a Halton(2, 3) sequence in `[-0.5, +0.5)` matching projection matrix jitter

## [04]-[CORE_IMAGE_AND_SWIFTUI]

Core Image `[[stitchable]]` kernels and SwiftUI `[[stitchable]]` shaders live in separate `.metallib` targets because `-fcikernel` breaks SwiftUI and Core Image `[[stitchable]]` linkage fails without `-framework CoreImage`:

```bash
xcrun -sdk macosx metal --config .config/xcode/metal.cfg -mmacosx-version-min=27.0 -framework CoreImage <ci_kernels>.metal -o <ci>.metallib
xcrun -sdk macosx metal --config .config/xcode/metal.cfg -mmacosx-version-min=27.0 <ui_effects>.metal -o <ui>.metallib
```

- Core Image `[[stitchable]]` functions sit inside `extern "C"` and `namespace coreimage`, linking `-framework CoreImage` for `sampler` members
- `-fcikernel` builds legacy Core Image kernels that `kernelWithFunctionName:fromMetalLibraryData:error:` rejects for `[[stitchable]]` functions
- Coordinate `CIContext` (`MTLCommandQueue` only) and `MTL4CommandQueue` passes strictly through one shared `MTLSharedEvent`:

```objcpp
auto make_shared_ci_context(id<MTLCommandQueue> metal3_queue, CVMetalTextureCacheRef texture_cache) -> CIContext* {
    return [CIContext contextWithMTLCommandQueue:metal3_queue
                                         options:@{kCIContextCacheIntermediates: @NO, kCIContextCVMetalTextureCache: (__bridge id)texture_cache}];
}

auto run_ci_after_metal4(id<MTL4CommandQueue> metal4_queue, id<MTLCommandQueue> metal3_queue, id<MTLSharedEvent> fence,
                         uint64_t step_ticket, CIContext* ci_context, CIImage* image, CIRenderDestination* destination) -> void {
    [metal4_queue signalEvent:fence value:step_ticket];
    id<MTLCommandBuffer> const ci_cb = [metal3_queue commandBuffer];
    [ci_cb encodeWaitForEvent:fence value:step_ticket];
    [ci_context startTaskToRender:image toDestination:destination error:nil];
    [ci_cb encodeSignalEvent:fence value:step_ticket + 1];
    [ci_cb commit];
    [metal4_queue waitForEvent:fence value:step_ticket + 1];
}
```

- Set `kCIContextCacheIntermediates: @NO` when custom Metal pipelines own tile caches, passing `kCIContextCVMetalTextureCache` for zero-copy imports
- Always set `CIRenderDestination.flipped = YES` when writing into Metal-origin top-left textures
- Never invoke `waitUntilCompleted` on `MTLCommandBuffer`; chain both queues strictly through `MTLSharedEvent` tickets
