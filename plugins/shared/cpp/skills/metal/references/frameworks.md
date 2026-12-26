# [FRAMEWORKS]

## [01]-[MPS]

- Track `MPSImage` wrappers by pointer identity and storage by texture identity. Remove individual wrappers with `removeObjectIdenticalTo:`
- `MPSCommandBuffer` can replace its underlying buffer during encoding. Read `rootCommandBuffer` to identify the active buffer
- Commit the active buffer before waiting. To wait on the submission from `commitAndContinue`, capture its root before the call
- Use the native Metal 4 encoding methods for unary and multiary array kernels and order dependencies against `MTLStageDispatch`
- Follow an array's `parent` to its buffer-backed ancestor. `userBuffer` is nil for storage MPS allocated internally
- Keep each array and kernel alive through completion. Declare the enclosing buffer range when an array view exposes no exact byte interval
- Keep `MPSTemporaryNDArray` within its originating command buffer and match `readCount` to its consuming encodes

## [02]-[MPSGRAPH]

- Check widths on the target backend. Keep reflect padding below the axis length and symmetric padding at or below it
- Where periodic padding is unavailable, concatenate wrapped slices with `concatTensors:dimension:name:`
- Submit a whole graph or executable through the `runAsyncWithMTL4CommandQueue:` selector family
- Pass an existing `MPSCommandBuffer` to `encodeToCommandBuffer:` to integrate graph work into a legacy submission
- Treat queue-based graph execution as a separate submission. Order its inputs and exported results by GPU events or completion

## [03]-[METALFX]

Create each MetalFX effect with an `MTL4Compiler` to encode it into an `MTL4CommandBuffer`.

| [INDEX] | [PROTOCOL]                     | [FACTORY_METHOD_WITH_COMPILER]                  | [ROLE]                                    |
| :-----: | :----------------------------- | :---------------------------------------------- | :---------------------------------------- |
|  [01]   | `MTL4FXSpatialScaler`          | `newSpatialScalerWithDevice:compiler:`          | Single-frame spatial upscaling            |
|  [02]   | `MTL4FXTemporalScaler`         | `newTemporalScalerWithDevice:compiler:`         | Motion-compensated temporal upscaling     |
|  [03]   | `MTL4FXTemporalDenoisedScaler` | `newTemporalDenoisedScalerWithDevice:compiler:` | Joint ray-traced denoising and upscaling  |
|  [04]   | `MTL4FXFrameInterpolator`      | `newFrameInterpolatorWithDevice:compiler:`      | Optical-flow intermediate frame synthesis |

Keep texture allocation extents and formats in the scaler descriptor. Derive per-frame input content extents and offsets from the active viewport. Use the descriptor's support and content-scale queries before selecting a scaler, and derive usage flags from the constructed scaler's requirements.

- Enable `inputContentPropertiesEnabled` for dynamic resolution and set `inputContentWidth` and `inputContentHeight` for each frame
- Set content offsets independently for color, depth, motion, and reactive mask when they occupy different texture regions
- Use motion vector scale `1` for pixel displacement from each current sample to its previous position in the active region's coordinate system
- Select `outputResolutionMotionVectorsEnabled` when vectors are produced at output resolution
- Match `depthReversed` to the depth convention and pass projection jitter in pixels through `jitterOffsetX` and `jitterOffsetY`
- Enable `jitteredMotionVectorsEnabled` when the vectors include projection jitter
- Bind a reactive mask in `0...1` to reduce history at pixels with unreliable motion, and provide exposure when the descriptor requires it
- Keep scaler history with its ordered queue. Reset after a camera cut, dropped history, or a change in the coordinate or depth convention
- Track pending history per stream with its producer dependency. On failure discard that history and any results that depend on it
- Use `requiresSynchronousInitialization` during preparation when an initial frame needs the final scaler's performance
- Treat MetalFX's internal work as a distinct stage boundary. Connect its `fence` to the input producers and output consumers of untracked resources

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
- `CIContext` made without a queue or device picks its renderer from the machine, and `kCIContextUseSoftwareRenderer: @YES` keeps it on the CPU
- With a nil destination command buffer, Core Image submits its own work outside waits encoded on the application's buffer
- `kCIContextCacheIntermediates: @NO` disables caching intermediate results, and `kCIContextCVMetalTextureCache` shares a host's texture cache
- Set output color space and alpha mode on `CIRenderDestination` so a texture consumer receives its declared color and coverage representation
- Interpret `CIImage.contentHeadroom` of zero as unknown. Carry headroom only across operations that preserve its meaning

## [05]-[SWIFTUI]

SwiftUI color effects use `[[stitchable]] half4 effect(float2 position, half4 color, ...)`. Bind uniforms through `Shader.Argument` in declaration order and load package shaders with `ShaderLibrary.bundle(.module)`. SwiftUI's shader interface has no function-constant arguments.

SwiftUI color effects take and return premultiplied color in the destination color space. Apply nonlinear transforms to straight RGB, handle zero alpha, then premultiply. Preserve extended-range values when the effect supports them.

`layerEffect` and `distortionEffect` take a `maxSampleOffset` bounding the largest source displacement on each axis over the animation. Add a displaced sample's stencil radius. Treat independent image arguments as separate textures outside the layer footprint.
