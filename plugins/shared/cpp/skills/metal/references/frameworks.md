# [FRAMEWORKS]

## [01]-[MPS]

- Track `MPSImage` wrappers by pointer identity and storage by texture identity. Remove individual wrappers with `removeObjectIdenticalTo:`
- `MPSCommandBuffer` can replace its underlying buffer during encoding. Read `rootCommandBuffer` to identify the active buffer
- Commit the active buffer before waiting. To wait on the submission from `commitAndContinue`, capture its root before the call
- Encode `MPSNDArrayUnaryKernel` with `encodeWithMTL4CommandEncoder:sourceArray:destinationArray:` and make its backing buffers resident
- Synchronize dependent work against `MTLStageDispatch` for Metal Performance Shaders array kernels

## [02]-[MPSGRAPH]

- Check widths on the target backend. Keep reflect padding below the axis length and symmetric padding at or below it
- Where periodic padding is unavailable, concatenate wrapped slices with `concatTensors:dimension:name:`
- Submit a whole graph or executable through the `runAsyncWithMTL4CommandQueue:` selector family
- Pass an existing `MPSCommandBuffer` to `encodeToCommandBuffer:` to integrate graph work into a legacy submission

## [03]-[METALFX]

Create each MetalFX effect with an `MTL4Compiler` to encode it into an `MTL4CommandBuffer`.

| [INDEX] | [PROTOCOL]                     | [FACTORY_METHOD_WITH_COMPILER]                  | [ROLE]                                    |
| :-----: | :----------------------------- | :---------------------------------------------- | :---------------------------------------- |
|  [01]   | `MTL4FXSpatialScaler`          | `newSpatialScalerWithDevice:compiler:`          | Single-frame spatial upscaling            |
|  [02]   | `MTL4FXTemporalScaler`         | `newTemporalScalerWithDevice:compiler:`         | Motion-compensated temporal upscaling     |
|  [03]   | `MTL4FXTemporalDenoisedScaler` | `newTemporalDenoisedScalerWithDevice:compiler:` | Joint ray-traced denoising and upscaling  |
|  [04]   | `MTL4FXFrameInterpolator`      | `newFrameInterpolatorWithDevice:compiler:`      | Optical-flow intermediate frame synthesis |

Configure temporal inputs from the renderer's coordinate conventions.

- Check `supportsMetal4FX:` on the descriptor class. For temporal scaling, check its supported input content scale range on the device
- Use motion vector scale `1` for pixel displacements from the current sample to its previous position
- Match `depthReversed` to the depth buffer's near and far convention
- Supply the projection's per-frame jitter in pixels through `jitterOffsetX` and `jitterOffsetY`
- Enable `jitteredMotionVectorsEnabled` on the temporal scaler descriptor when its motion vectors include jitter
- Set `reset` when temporal history becomes invalid, such as after a camera cut

## [04]-[CORE_IMAGE]

Include `<CoreImage/CoreImage.h>` and link `[[stitchable]]` Core Image kernels with `-framework CoreImage`. Legacy Core Image kernels use `extern "C"` and `-fcikernel`.

For Core Image work between `MTL4CommandQueue` submissions, create `CIContext` on an `MTLCommandQueue` and pass its command buffer to the render destination.

```objcpp
auto render(CIContext* context, CIImage* image, id<MTLTexture> target, id<MTLCommandBuffer> commands, NSError** error) -> CIRenderTask* {
    CIRenderDestination* const destination = [[CIRenderDestination alloc] initWithMTLTexture:target commandBuffer:commands];
    destination.flipped = YES;
    return [context startTaskToRender:image toDestination:destination error:error];
}
```

- Set `flipped` when the Metal consumer expects the logical top row at texture row zero
- Signal input readiness on the producer queue. Encode the Core Image wait and render
- Signal output readiness and commit after task creation succeeds
- Consumers wait on the output-ready event at the same ticket. Use distinct events so later input signals cannot satisfy earlier output waits
- With a nil destination command buffer, Core Image submits its own work outside waits encoded on the application's buffer
- `kCIContextCacheIntermediates: @NO` disables caching intermediate results, and `kCIContextCVMetalTextureCache` shares a host's texture cache

## [05]-[SWIFTUI]

- Bind `Shader.Argument` in declaration order. Use `ShaderLibrary.bundle(.module)` when the shader ships in a package resource bundle
- Use one explicit `.image` argument. When independent color and coverage textures are required, compose them in an explicit Metal pass
- Derive `maxSampleOffset` from the greatest reachable displacement in layer coordinates, including both axes and every animation phase
- Color effects receive premultiplied color in the destination space. Use straight RGB for nonlinear transforms and restore association on output
- Keep wide-gamut and extended-range values through explicit passes. Establish texture format and color space when routing through Core Image
