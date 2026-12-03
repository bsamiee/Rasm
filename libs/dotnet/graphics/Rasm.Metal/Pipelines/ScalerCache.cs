using BitFaster.Caching;
using BitFaster.Caching.Lru;
using CoreGraphics;
using Metal;
using MetalFX;
using MetalPerformanceShaders;
using Rasm.Imaging;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Passes;

namespace Rasm.Metal.Pipelines;

// --- [MODELS] --------------------------------------------------------------------------

internal readonly record struct SpatialKey(PixelExtent Input, PixelExtent Output, MTLPixelFormat ColorFormat, MTLPixelFormat OutputFormat, MTLFXSpatialScalerColorProcessingMode Mode);

internal readonly record struct TemporalKey(
    TemporalHistory History, PixelExtent Input, PixelExtent Output, MTLPixelFormat ColorFormat, MTLPixelFormat DepthFormat, MTLPixelFormat MotionFormat, MTLPixelFormat OutputFormat,
    bool AutoExposure, Option<MTLPixelFormat> ReactiveFormat);

internal readonly record struct TemporalDenoisedKey(
    TemporalKey Base, MTLPixelFormat DiffuseFormat, MTLPixelFormat SpecularFormat, MTLPixelFormat NormalFormat, MTLPixelFormat RoughnessFormat,
    Option<MTLPixelFormat> HitDistanceFormat, Option<MTLPixelFormat> StrengthFormat, Option<MTLPixelFormat> TransparencyFormat);

internal sealed class LockedScaler<T>(T scaler) : IDisposable where T : IDisposable {
    internal Lock Gate { get; } = new();
    internal T Scaler { get; } = scaler;

    public void Dispose() => Scaler.Dispose();
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed unsafe class ScalerCache(IMTLDevice device) : IDisposable {
    private readonly IScopedCache<SpatialKey, LockedScaler<IMTLFXSpatialScaler>> spatial =
        new ConcurrentLruBuilder<SpatialKey, LockedScaler<IMTLFXSpatialScaler>>().WithCapacity(16).AsScopedCache().WithAtomicGetOrAdd().Build();
    private readonly IScopedCache<TemporalKey, LockedScaler<IMTLFXTemporalScaler>> temporal =
        new ConcurrentLruBuilder<TemporalKey, LockedScaler<IMTLFXTemporalScaler>>().WithCapacity(8).AsScopedCache().WithAtomicGetOrAdd().Build();
    private readonly IScopedCache<TemporalDenoisedKey, LockedScaler<IMTLFXTemporalDenoisedScaler>> temporalDenoised =
        new ConcurrentLruBuilder<TemporalDenoisedKey, LockedScaler<IMTLFXTemporalDenoisedScaler>>().WithCapacity(8).AsScopedCache().WithAtomicGetOrAdd().Build();

    // --- [SCALERS]

    internal IO<Lifetime<LockedScaler<IMTLFXSpatialScaler>>> Spatial(SpatialKey key) =>
        use(IO.lift(() => PipelineCache.Cached(spatial, key, () =>
            from supported in Fault.Unless(MTLFXSpatialScalerDescriptor.SupportsDevice(device), MetalReason.Missing, device.Name)
            from descriptor in SpatialDescriptor(key)
            from scaler in CreatedSpatial(descriptor, key)
            select scaler)));

    internal IO<Lifetime<LockedScaler<IMTLFXTemporalScaler>>> Temporal(TemporalKey key) =>
        use(IO.lift(() => PipelineCache.Cached(temporal, key, () =>
            from supported in Fault.Unless(MTLFXTemporalScalerDescriptor.SupportsDevice(device), MetalReason.Missing, device.Name)
            from bounded in InRange(key.Input, key.Output, MTLFXTemporalScalerDescriptor.GetSupportedInputContentMinScale(device), MTLFXTemporalScalerDescriptor.GetSupportedInputContentMaxScale(device))
            from descriptor in TemporalDescriptor(key)
            from scaler in CreatedTemporal(descriptor, key)
            select scaler)));

    internal IO<Lifetime<LockedScaler<IMTLFXTemporalDenoisedScaler>>> TemporalDenoised(TemporalDenoisedKey key) =>
        use(IO.lift(() => PipelineCache.Cached(temporalDenoised, key, () =>
            from supported in Fault.Unless(MTLFXTemporalDenoisedScalerDescriptor.SupportsDevice(device), MetalReason.Missing, device.Name)
            from bounded in InRange(
                key.Base.Input, key.Base.Output, MTLFXTemporalDenoisedScalerDescriptor.GetSupportedInputContentMinScale(device), MTLFXTemporalDenoisedScalerDescriptor.GetSupportedInputContentMaxScale(device))
            from scaler in CreatedTemporalDenoised(key)
            select scaler)));

    private static Fin<MTLFXSpatialScalerDescriptor> SpatialDescriptor(object subject) {
        void* handle = null;
        RasmMetalStatus status = NativeMethods.rasm_metal_fx_spatial_descriptor_create(&handle);
        return Denoiser.Adopted<MTLFXSpatialScalerDescriptor>(status, (nint)handle, subject);
    }

    private static Fin<MTLFXTemporalScalerDescriptor> TemporalDescriptor(object subject) {
        void* handle = null;
        RasmMetalStatus status = NativeMethods.rasm_metal_fx_temporal_descriptor_create(&handle);
        return Denoiser.Adopted<MTLFXTemporalScalerDescriptor>(status, (nint)handle, subject);
    }

    private Fin<LockedScaler<IMTLFXSpatialScaler>> CreatedSpatial(MTLFXSpatialScalerDescriptor descriptor, SpatialKey key) {
        using (descriptor) {
            descriptor.InputWidth = (nuint)key.Input.Width;
            descriptor.InputHeight = (nuint)key.Input.Height;
            descriptor.OutputWidth = (nuint)key.Output.Width;
            descriptor.OutputHeight = (nuint)key.Output.Height;
            descriptor.ColorTextureFormat = key.ColorFormat;
            descriptor.OutputTextureFormat = key.OutputFormat;
            descriptor.ColorProcessingMode = key.Mode;
            return Optional(descriptor.Create(device)).ToFin(Fault.Of(MetalReason.Refused, key)).Map(static scaler => new LockedScaler<IMTLFXSpatialScaler>(scaler));
        }
    }

    private Fin<LockedScaler<IMTLFXTemporalScaler>> CreatedTemporal(MTLFXTemporalScalerDescriptor descriptor, TemporalKey key) {
        using (descriptor) {
            descriptor.InputWidth = (nuint)key.Input.Width;
            descriptor.InputHeight = (nuint)key.Input.Height;
            descriptor.OutputWidth = (nuint)key.Output.Width;
            descriptor.OutputHeight = (nuint)key.Output.Height;
            descriptor.ColorTextureFormat = key.ColorFormat;
            descriptor.DepthTextureFormat = key.DepthFormat;
            descriptor.MotionTextureFormat = key.MotionFormat;
            descriptor.OutputTextureFormat = key.OutputFormat;
            descriptor.AutoExposureEnabled = key.AutoExposure;
            descriptor.RequiresSynchronousInitialization = true;
            if (key.ReactiveFormat.Case is MTLPixelFormat reactive) {
                descriptor.ReactiveMaskTextureEnabled = true;
                descriptor.ReactiveMaskTextureFormat = reactive;
            }
            return Optional(descriptor.Create(device)).ToFin(Fault.Of(MetalReason.Refused, key)).Map(static scaler => new LockedScaler<IMTLFXTemporalScaler>(scaler));
        }
    }

    private Fin<LockedScaler<IMTLFXTemporalDenoisedScaler>> CreatedTemporalDenoised(TemporalDenoisedKey key) {
        using MTLFXTemporalDenoisedScalerDescriptor descriptor = new() {
            InputWidth = (nuint)key.Base.Input.Width,
            InputHeight = (nuint)key.Base.Input.Height,
            OutputWidth = (nuint)key.Base.Output.Width,
            OutputHeight = (nuint)key.Base.Output.Height,
            ColorTextureFormat = key.Base.ColorFormat,
            DepthTextureFormat = key.Base.DepthFormat,
            MotionTextureFormat = key.Base.MotionFormat,
            DiffuseAlbedoTextureFormat = key.DiffuseFormat,
            SpecularAlbedoTextureFormat = key.SpecularFormat,
            NormalTextureFormat = key.NormalFormat,
            RoughnessTextureFormat = key.RoughnessFormat,
            OutputTextureFormat = key.Base.OutputFormat,
            AutoExposureEnabled = key.Base.AutoExposure,
            RequiresSynchronousInitialization = true,
        };
        if (key.Base.ReactiveFormat.Case is MTLPixelFormat reactive) {
            descriptor.ReactiveMaskTextureEnabled = true;
            descriptor.ReactiveMaskTextureFormat = reactive;
        }
        if (key.HitDistanceFormat.Case is MTLPixelFormat hit) {
            descriptor.SpecularHitDistanceTextureEnabled = true;
            descriptor.SpecularHitDistanceTextureFormat = hit;
        }
        if (key.StrengthFormat.Case is MTLPixelFormat strength) {
            descriptor.DenoiseStrengthMaskTextureEnabled = true;
            descriptor.DenoiseStrengthMaskTextureFormat = strength;
        }
        if (key.TransparencyFormat.Case is MTLPixelFormat transparency) {
            descriptor.TransparencyOverlayTextureEnabled = true;
            descriptor.TransparencyOverlayTextureFormat = transparency;
        }
        return Optional(descriptor.Create(device)).ToFin(Fault.Of(MetalReason.Refused, key)).Map(static scaler => new LockedScaler<IMTLFXTemporalDenoisedScaler>(scaler));
    }

    private static Fin<Unit> InRange(PixelExtent input, PixelExtent output, float min, float max) {
        float scaleX = (float)output.Width / input.Width;
        float scaleY = (float)output.Height / input.Height;
        return Fault.Unless(scaleX >= min && scaleX <= max && scaleY >= min && scaleY <= max, ImagingReason.Range, (input, output, min, max));
    }

    // --- [RELEASE]

    public void Dispose() {
        spatial.Clear();
        temporal.Clear();
        temporalDenoised.Clear();
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Upscaling {
    internal static IO<Unit> Encode(CommandScope scope, PixelPass.Upscaled pass, MPSImage source, MPSImage destination) =>
        from input in source.Colored
        from output in destination.Colored
        from matched in IO.lift(Fault.Unless(output == pass.Extent, MetalReason.Mismatch, (output, pass.Extent)))
        from encoded in pass.Method.Switch((Scope: scope, Source: source, Destination: destination, Input: input, Output: output),
            spatial: static (state, spatial) => Spatial(state.Scope, state.Source, state.Destination, state.Input, state.Output, spatial.ColorMode),
            temporal: static (state, temporal) => Temporal(state.Scope, state.Source, state.Destination, state.Input, state.Output, temporal.Inputs),
            temporalDenoised: static (state, denoised) => TemporalDenoised(state.Scope, state.Source, state.Destination, state.Input, state.Output, denoised.Inputs, denoised.Guides))
        select encoded;

    private static IO<Unit> Spatial(CommandScope scope, MPSImage source, MPSImage destination, PixelExtent input, PixelExtent output, UpscaleColorMode mode) =>
        (from held in scope.Encoder.Scalers.Spatial(new SpatialKey(input, output, source.PixelFormat, destination.PixelFormat, mode.Code()))
         from encoded in Target(scope, destination, output, held.Value.Scaler.OutputTextureUsage, target => IO.lift(() => {
             lock (held.Value.Gate) {
                 IMTLFXSpatialScaler scaler = held.Value.Scaler;
                 ignore(scope.Buffer.Spent((long)output.Width * output.Height));
                 scaler.InputContentWidth = (nuint)input.Width;
                 scaler.InputContentHeight = (nuint)input.Height;
                 scaler.ColorTexture = source.Texture;
                 scaler.OutputTexture = target;
                 try {
                     scaler.Encode(scope.Buffer.RootCommandBuffer);
                 } finally {
                     scaler.ColorTexture = null;
                     scaler.OutputTexture = null;
                 }
             }
             return unit;
         }))
         select encoded).Bracket();

    private static IO<Unit> Temporal(CommandScope scope, MPSImage source, MPSImage destination, PixelExtent input, PixelExtent output, TemporalInputs inputs) =>
        (from depth in scope.Image(inputs.Depth)
         from motion in scope.Image(inputs.Motion)
         from reactive in inputs.Reactive.TraverseM(scope.Image).As()
         from exposure in ExposureHalf(scope, inputs.Exposure)
         from held in scope.Encoder.Scalers.Temporal(new TemporalKey(
             inputs.History, input, output, source.PixelFormat, depth.PixelFormat, motion.PixelFormat, destination.PixelFormat,
             exposure.IsNone, reactive.Map(static image => image.PixelFormat)))
         from encoded in Target(scope, destination, output, held.Value.Scaler.OutputTextureUsage, target => IO.lift(() => {
             lock (held.Value.Gate) {
                 IMTLFXTemporalScaler scaler = held.Value.Scaler;
                 ignore(scope.Buffer.Spent((long)output.Width * output.Height));
                 scaler.InputContentWidth = (nuint)input.Width;
                 scaler.InputContentHeight = (nuint)input.Height;
                 scaler.ColorTexture = source.Texture;
                 scaler.DepthTexture = depth.Texture;
                 scaler.MotionTexture = motion.Texture;
                 scaler.ExposureTexture = exposure.ValueUnsafe();
                 scaler.ReactiveMaskTexture = reactive.Map(static image => image.Texture).ValueUnsafe();
                 scaler.OutputTexture = target;
                 scaler.PreExposure = inputs.PreExposure;
                 scaler.JitterOffsetX = inputs.Jitter.X;
                 scaler.JitterOffsetY = inputs.Jitter.Y;
                 scaler.MotionVectorScaleX = inputs.MotionScale.X;
                 scaler.MotionVectorScaleY = inputs.MotionScale.Y;
                 scaler.DepthReversed = inputs.DepthReversed;
                 scaler.Reset = inputs.Reset;
                 try {
                     scaler.Encode(scope.Buffer.RootCommandBuffer);
                 } finally {
                     scaler.ColorTexture = null;
                     scaler.DepthTexture = null;
                     scaler.MotionTexture = null;
                     scaler.ExposureTexture = null;
                     scaler.ReactiveMaskTexture = null;
                     scaler.OutputTexture = null;
                 }
             }
             return unit;
         }))
         select encoded).Bracket();

    private static IO<Unit> TemporalDenoised(CommandScope scope, MPSImage source, MPSImage destination, PixelExtent input, PixelExtent output, TemporalInputs inputs, TemporalDenoiseGuides guides) =>
        (from depth in scope.Image(inputs.Depth)
         from motion in scope.Image(inputs.Motion)
         from diffuse in scope.Image(guides.DiffuseAlbedo)
         from specular in scope.Image(guides.SpecularAlbedo)
         from normal in scope.Image(guides.Normal)
         from roughness in scope.Image(guides.Roughness)
         from reactive in inputs.Reactive.TraverseM(scope.Image).As()
         from hit in guides.SpecularHitDistance.TraverseM(scope.Image).As()
         from strength in guides.DenoiseStrength.TraverseM(scope.Image).As()
         from transparency in guides.TransparencyOverlay.TraverseM(scope.Image).As()
         from exposure in ExposureHalf(scope, inputs.Exposure)
         from held in scope.Encoder.Scalers.TemporalDenoised(new TemporalDenoisedKey(
             new TemporalKey(inputs.History, input, output, source.PixelFormat, depth.PixelFormat, motion.PixelFormat, destination.PixelFormat,
                 exposure.IsNone, reactive.Map(static image => image.PixelFormat)),
             diffuse.PixelFormat, specular.PixelFormat, normal.PixelFormat, roughness.PixelFormat,
             hit.Map(static image => image.PixelFormat), strength.Map(static image => image.PixelFormat), transparency.Map(static image => image.PixelFormat)))
         from encoded in Target(scope, destination, output, held.Value.Scaler.OutputTextureUsage, target => IO.lift(() => {
             lock (held.Value.Gate) {
                 IMTLFXTemporalDenoisedScaler scaler = held.Value.Scaler;
                 ignore(scope.Buffer.Spent((long)output.Width * output.Height));
                 scaler.ColorTexture = source.Texture;
                 scaler.DepthTexture = depth.Texture;
                 scaler.MotionTexture = motion.Texture;
                 scaler.DiffuseAlbedoTexture = diffuse.Texture;
                 scaler.SpecularAlbedoTexture = specular.Texture;
                 scaler.NormalTexture = normal.Texture;
                 scaler.RoughnessTexture = roughness.Texture;
                 scaler.SpecularHitDistanceTexture = hit.Map(static image => image.Texture).ValueUnsafe();
                 scaler.DenoiseStrengthMaskTexture = strength.Map(static image => image.Texture).ValueUnsafe();
                 scaler.TransparencyOverlayTexture = transparency.Map(static image => image.Texture).ValueUnsafe();
                 scaler.ExposureTexture = exposure.ValueUnsafe();
                 scaler.ReactiveMaskTexture = reactive.Map(static image => image.Texture).ValueUnsafe();
                 scaler.OutputTexture = target;
                 scaler.PreExposure = inputs.PreExposure;
                 scaler.JitterOffsetX = inputs.Jitter.X;
                 scaler.JitterOffsetY = inputs.Jitter.Y;
                 scaler.MotionVectorScaleX = inputs.MotionScale.X;
                 scaler.MotionVectorScaleY = inputs.MotionScale.Y;
                 scaler.DepthReversed = inputs.DepthReversed;
                 scaler.ShouldResetHistory = inputs.Reset;
                 scaler.WorldToViewMatrix = (NMatrix4)guides.WorldToView;
                 scaler.ViewToClipMatrix = (NMatrix4)guides.ViewToClip;
                 try {
                     scaler.Encode(scope.Buffer.RootCommandBuffer);
                 } finally {
                     scaler.ColorTexture = null;
                     scaler.DepthTexture = null;
                     scaler.MotionTexture = null;
                     scaler.DiffuseAlbedoTexture = null;
                     scaler.SpecularAlbedoTexture = null;
                     scaler.NormalTexture = null;
                     scaler.RoughnessTexture = null;
                     scaler.SpecularHitDistanceTexture = null;
                     scaler.DenoiseStrengthMaskTexture = null;
                     scaler.TransparencyOverlayTexture = null;
                     scaler.ExposureTexture = null;
                     scaler.ReactiveMaskTexture = null;
                     scaler.OutputTexture = null;
                 }
             }
             return unit;
         }))
         select encoded).Bracket();

    private static IO<Unit> Target(CommandScope scope, MPSImage destination, PixelExtent extent, MTLTextureUsage required, Func<IMTLTexture, IO<Unit>> encode) =>
        destination.Texture.StorageMode is MTLStorageMode.Private && destination.Texture.Usage.HasFlag(required)
            ? encode(destination.Texture)
            : (from scratch in scope.Scratch(extent)
               from encoded in encode(scratch.Texture)
               from copied in scope.Copy(scratch, destination, extent)
               select copied).Bracket();

    private static IO<Option<IMTLTexture>> ExposureHalf(CommandScope scope, Option<PixelPass> exposure) =>
        exposure.TraverseM(pass =>
            from image in scope.Image(pass)
            from half in image.Texture is { Width: 1, Height: 1, PixelFormat: MTLPixelFormat.R16Float, StorageMode: MTLStorageMode.Private }
                ? IO.pure(image.Texture)
                : from descriptor in use(static () => new MTLTextureDescriptor {
                    TextureType = MTLTextureType.k2D,
                    PixelFormat = MTLPixelFormat.R16Float,
                    Width = 1,
                    Height = 1,
                    Usage = MTLTextureUsage.ShaderRead | MTLTextureUsage.ShaderWrite,
                    StorageMode = MTLStorageMode.Private,
                })
                  from texture in use(IO.lift(() => Optional(scope.Encoder.Device.CreateTexture(descriptor)).ToFin(Fault.Of(MetalReason.Refused, MTLPixelFormat.R16Float))))
                  from wrapped in use(() => new MPSImage(texture, 1u))
                  from converted in scope.Dispatch("exposure_half", wrapped, [image])
                  select texture
            select half).As();
}
