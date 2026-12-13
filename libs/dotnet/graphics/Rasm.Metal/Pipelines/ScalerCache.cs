using System.Runtime.InteropServices;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using CoreGraphics;
using Foundation;
using Metal;
using MetalFX;
using MetalPerformanceShaders;
using ObjCRuntime;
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
    private readonly IScopedCache<SpatialKey, LockedScaler<IMTLFXSpatialScaler>> _spatial =
        new ConcurrentLruBuilder<SpatialKey, LockedScaler<IMTLFXSpatialScaler>>().WithCapacity(16).AsScopedCache().WithAtomicGetOrAdd().Build();
    private readonly IScopedCache<TemporalKey, LockedScaler<IMTLFXTemporalScaler>> _temporal =
        new ConcurrentLruBuilder<TemporalKey, LockedScaler<IMTLFXTemporalScaler>>().WithCapacity(8).AsScopedCache().WithAtomicGetOrAdd().Build();
    private readonly IScopedCache<TemporalDenoisedKey, LockedScaler<IMTLFXTemporalDenoisedScaler>> _temporalDenoised =
        new ConcurrentLruBuilder<TemporalDenoisedKey, LockedScaler<IMTLFXTemporalDenoisedScaler>>().WithCapacity(8).AsScopedCache().WithAtomicGetOrAdd().Build();

    static ScalerCache() => _ = NativeLibrary.TryLoad(Constants.MetalFXLibrary, out _);

    // --- [SCALERS]

    internal IO<Lifetime<LockedScaler<IMTLFXSpatialScaler>>> Spatial(SpatialKey key)
        => use(IO.lift(() => PipelineCache.Cached(_spatial, key, () =>
            from supported in Fault.Unless(MTLFXSpatialScalerDescriptor.SupportsDevice(device), MetalReason.Missing, device.Name)
            from descriptor in Descriptor<MTLFXSpatialScalerDescriptor>(NativeMethods.rasm_metal_fx_spatial_descriptor_create, key)
            from scaler in CreatedSpatial(descriptor, key)
            select scaler)));

    internal IO<Lifetime<LockedScaler<IMTLFXTemporalScaler>>> Temporal(TemporalKey key)
        => use(IO.lift(() => PipelineCache.Cached(_temporal, key, () =>
            from supported in Fault.Unless(MTLFXTemporalScalerDescriptor.SupportsDevice(device), MetalReason.Missing, device.Name)
            from bounded in InRange(key.Input, key.Output, MTLFXTemporalScalerDescriptor.GetSupportedInputContentMinScale(device), MTLFXTemporalScalerDescriptor.GetSupportedInputContentMaxScale(device))
            from descriptor in Descriptor<MTLFXTemporalScalerDescriptor>(NativeMethods.rasm_metal_fx_temporal_descriptor_create, key)
            from scaler in CreatedTemporal(descriptor, key)
            select scaler)));

    internal IO<Lifetime<LockedScaler<IMTLFXTemporalDenoisedScaler>>> TemporalDenoised(TemporalDenoisedKey key)
        => use(IO.lift(() => PipelineCache.Cached(_temporalDenoised, key, () =>
            from supported in Fault.Unless(MTLFXTemporalDenoisedScalerDescriptor.SupportsDevice(device), MetalReason.Missing, device.Name)
            from bounded in InRange(
                key.Base.Input, key.Base.Output, MTLFXTemporalDenoisedScalerDescriptor.GetSupportedInputContentMinScale(device), MTLFXTemporalDenoisedScalerDescriptor.GetSupportedInputContentMaxScale(device))
            from scaler in CreatedTemporalDenoised(key)
            select scaler)));

    private Fin<LockedScaler<IMTLFXSpatialScaler>> CreatedSpatial(MTLFXSpatialScalerDescriptor descriptor, SpatialKey key) {
        using (descriptor) {
            descriptor.InputWidth = (nuint)key.Input.Width;
            descriptor.InputHeight = (nuint)key.Input.Height;
            descriptor.OutputWidth = (nuint)key.Output.Width;
            descriptor.OutputHeight = (nuint)key.Output.Height;
            descriptor.ColorTextureFormat = key.ColorFormat;
            descriptor.OutputTextureFormat = key.OutputFormat;
            descriptor.ColorProcessingMode = key.Mode;
            return Locked(descriptor.Create(device), key);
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
            descriptor.ReactiveMaskTextureEnabled = key.ReactiveFormat.IsSome;
            descriptor.ReactiveMaskTextureFormat = key.ReactiveFormat.IfNone(MTLPixelFormat.Invalid);
            return Locked(descriptor.Create(device), key);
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
            ReactiveMaskTextureEnabled = key.Base.ReactiveFormat.IsSome,
            ReactiveMaskTextureFormat = key.Base.ReactiveFormat.IfNone(MTLPixelFormat.Invalid),
            SpecularHitDistanceTextureEnabled = key.HitDistanceFormat.IsSome,
            SpecularHitDistanceTextureFormat = key.HitDistanceFormat.IfNone(MTLPixelFormat.Invalid),
            DenoiseStrengthMaskTextureEnabled = key.StrengthFormat.IsSome,
            DenoiseStrengthMaskTextureFormat = key.StrengthFormat.IfNone(MTLPixelFormat.Invalid),
            TransparencyOverlayTextureEnabled = key.TransparencyFormat.IsSome,
            TransparencyOverlayTextureFormat = key.TransparencyFormat.IfNone(MTLPixelFormat.Invalid),
        };
        return Locked(descriptor.Create(device), key);
    }

    private delegate void* DescriptorFactory(rasm_metal_error** error);

    private static Fin<T> Descriptor<T>(DescriptorFactory create, object key) where T : NSObject {
        rasm_metal_error* error = null;
        try {
            return Runtime.GetNSObject<T>((nint)create(&error), owns: true) switch {
                { } made => made,
                _ => Denoiser.Status(rasm_metal_status.failed, error, key).Bind<T>(_ => Fault.Of(MetalReason.Refused, key)),
            };
        } finally {
            NativeMethods.rasm_metal_error_destroy(error);
        }
    }

    private static Fin<LockedScaler<T>> Locked<T>(T? scaler, object key) where T : class, IDisposable
        => Optional(scaler).ToFin(Fault.Of(MetalReason.Refused, key)).Map(static created => new LockedScaler<T>(created));

    private static Fin<Unit> InRange(PixelExtent input, PixelExtent output, float min, float max) {
        float scaleX = (float)output.Width / input.Width;
        float scaleY = (float)output.Height / input.Height;
        return Fault.Unless(scaleX >= min && scaleX <= max && scaleY >= min && scaleY <= max, ImagingReason.Range, (input, output, min, max));
    }

    // --- [RELEASE]

    public void Dispose() {
        _spatial.Clear();
        _temporal.Clear();
        _temporalDenoised.Clear();
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Upscaling {
    internal static IO<Unit> Encode(CommandScope scope, PixelPass.Upscaled pass, MPSImage source, MPSImage destination)
        => from input in source.Colored
           from output in destination.Colored
           from matched in IO.lift(Fault.Unless(output == pass.Extent, MetalReason.Mismatch, (output, pass.Extent)))
           from encoded in pass.Method.Switch((Scope: scope, Source: source.Texture, Destination: destination, Input: input, Output: output),
               spatial: static (state, spatial) => Spatial(state.Scope, state.Source, state.Destination, state.Input, state.Output, spatial.ColorMode),
               temporal: static (state, temporal) => Temporal(state.Scope, state.Source, state.Destination, state.Input, state.Output, temporal.Inputs),
               temporalDenoised: static (state, denoised) => TemporalDenoised(state.Scope, state.Source, state.Destination, state.Input, state.Output, denoised.Inputs, denoised.Guides))
           select encoded;

    private static IO<Unit> Spatial(CommandScope scope, IMTLTexture source, MPSImage destination, PixelExtent input, PixelExtent output, UpscaleColorMode mode)
        => (from held in scope.Encoder.Scalers.Spatial(new SpatialKey(input, output, source.PixelFormat, destination.PixelFormat, mode.Code()))
            let scaler = held.Value.Scaler
            from encoded in Target(scope, destination, output, scaler.OutputTextureUsage, [(source, scaler.ColorTextureUsage)], target => IO.lift(() => {
                lock (held.Value.Gate) {
                    ignore(scope.Buffer.Spent((long)output.Width * output.Height));
                    scaler.InputContentWidth = (nuint)input.Width;
                    scaler.InputContentHeight = (nuint)input.Height;
                    scaler.ColorTexture = source;
                    scaler.OutputTexture = target;
                    try {
                        using IMTLCommandBuffer root = scope.Buffer.RootCommandBuffer;
                        scaler.Encode(root);
                    } finally {
                        scaler.ColorTexture = null;
                        scaler.OutputTexture = null;
                    }
                }

                return unit;
            }))
            select encoded).Bracket();

    private static IO<Unit> Temporal(CommandScope scope, IMTLTexture source, MPSImage destination, PixelExtent input, PixelExtent output, TemporalInputs inputs)
        => (from depth in MatchedGuide(scope, inputs.Depth, input)
            from motion in MatchedGuide(scope, inputs.Motion, input)
            from reactive in inputs.Reactive.TraverseM(pass => MatchedGuide(scope, pass, input)).As()
            from held in scope.Encoder.Scalers.Temporal(new TemporalKey(
                inputs.History, input, output, source.PixelFormat, depth.PixelFormat, motion.PixelFormat, destination.PixelFormat,
                inputs.Exposure.IsNone, reactive.Map(static texture => texture.PixelFormat)))
            from exposure in ExposureHalf(scope, inputs.Exposure)
            let scaler = held.Value.Scaler
            let reactiveTexture = reactive.ValueUnsafe()
            let exposureTexture = exposure.ValueUnsafe()
            from encoded in Target(scope, destination, output, scaler.OutputTextureUsage, [
                (source, scaler.ColorTextureUsage), (depth, scaler.DepthTextureUsage), (motion, scaler.MotionTextureUsage),
             (exposureTexture, MTLTextureUsage.ShaderRead), (reactiveTexture, scaler.ReactiveTextureUsage),
         ], target => IO.lift(() => {
             lock (held.Value.Gate) {
                 ignore(scope.Buffer.Spent((long)output.Width * output.Height));
                 scaler.InputContentWidth = (nuint)input.Width;
                 scaler.InputContentHeight = (nuint)input.Height;
                 scaler.ColorTexture = source;
                 scaler.DepthTexture = depth;
                 scaler.MotionTexture = motion;
                 scaler.ExposureTexture = exposureTexture;
                 scaler.ReactiveMaskTexture = reactiveTexture;
                 scaler.OutputTexture = target;
                 scaler.PreExposure = inputs.PreExposure;
                 scaler.JitterOffsetX = inputs.Jitter.X;
                 scaler.JitterOffsetY = inputs.Jitter.Y;
                 scaler.MotionVectorScaleX = inputs.MotionScale.X;
                 scaler.MotionVectorScaleY = inputs.MotionScale.Y;
                 scaler.DepthReversed = inputs.DepthReversed;
                 scaler.Reset = inputs.Reset;
                 try {
                     using IMTLCommandBuffer root = scope.Buffer.RootCommandBuffer;
                     scaler.Encode(root);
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

    private static IO<Unit> TemporalDenoised(CommandScope scope, IMTLTexture source, MPSImage destination, PixelExtent input, PixelExtent output, TemporalInputs inputs, TemporalDenoiseGuides guides)
        => (from depth in MatchedGuide(scope, inputs.Depth, input)
            from motion in MatchedGuide(scope, inputs.Motion, input)
            from diffuse in MatchedGuide(scope, guides.DiffuseAlbedo, input)
            from specular in MatchedGuide(scope, guides.SpecularAlbedo, input)
            from normal in MatchedGuide(scope, guides.Normal, input)
            from roughness in MatchedGuide(scope, guides.Roughness, input)
            from reactive in inputs.Reactive.TraverseM(pass => MatchedGuide(scope, pass, input)).As()
            from hit in guides.SpecularHitDistance.TraverseM(pass => MatchedGuide(scope, pass, input)).As()
            from strength in guides.DenoiseStrength.TraverseM(pass => MatchedGuide(scope, pass, input)).As()
            from transparency in guides.TransparencyOverlay.TraverseM(pass => MatchedGuide(scope, pass, input)).As()
            from held in scope.Encoder.Scalers.TemporalDenoised(new TemporalDenoisedKey(
                new TemporalKey(inputs.History, input, output, source.PixelFormat, depth.PixelFormat, motion.PixelFormat, destination.PixelFormat,
                    inputs.Exposure.IsNone, reactive.Map(static texture => texture.PixelFormat)),
                diffuse.PixelFormat, specular.PixelFormat, normal.PixelFormat, roughness.PixelFormat,
                hit.Map(static texture => texture.PixelFormat), strength.Map(static texture => texture.PixelFormat), transparency.Map(static texture => texture.PixelFormat)))
            from exposure in ExposureHalf(scope, inputs.Exposure)
            let scaler = held.Value.Scaler
            let reactiveTexture = reactive.ValueUnsafe()
            let exposureTexture = exposure.ValueUnsafe()
            let hitTexture = hit.ValueUnsafe()
            let strengthTexture = strength.ValueUnsafe()
            let transparencyTexture = transparency.ValueUnsafe()
            from encoded in Target(scope, destination, output, scaler.OutputTextureUsage, [
                (source, scaler.ColorTextureUsage), (depth, scaler.DepthTextureUsage), (motion, scaler.MotionTextureUsage), (diffuse, scaler.DiffuseAlbedoTextureUsage),
             (specular, scaler.SpecularAlbedoTextureUsage), (normal, scaler.NormalTextureUsage), (roughness, scaler.RoughnessTextureUsage),
             (hitTexture, scaler.SpecularHitDistanceTextureUsage), (strengthTexture, scaler.DenoiseStrengthMaskTextureUsage), (transparencyTexture, scaler.TransparencyOverlayTextureUsage),
             (exposureTexture, MTLTextureUsage.ShaderRead), (reactiveTexture, scaler.ReactiveTextureUsage),
         ], target => IO.lift(() => {
             lock (held.Value.Gate) {
                 ignore(scope.Buffer.Spent((long)output.Width * output.Height));
                 scaler.ColorTexture = source;
                 scaler.DepthTexture = depth;
                 scaler.MotionTexture = motion;
                 scaler.DiffuseAlbedoTexture = diffuse;
                 scaler.SpecularAlbedoTexture = specular;
                 scaler.NormalTexture = normal;
                 scaler.RoughnessTexture = roughness;
                 scaler.SpecularHitDistanceTexture = hitTexture;
                 scaler.DenoiseStrengthMaskTexture = strengthTexture;
                 scaler.TransparencyOverlayTexture = transparencyTexture;
                 scaler.ExposureTexture = exposureTexture;
                 scaler.ReactiveMaskTexture = reactiveTexture;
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
                     using IMTLCommandBuffer root = scope.Buffer.RootCommandBuffer;
                     scaler.Encode(root);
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

    private static IO<IMTLTexture> MatchedGuide(CommandScope scope, PixelPass pass, PixelExtent expected)
        => from image in scope.Image(pass)
           from extent in image.Colored
           let texture = image.Texture
           from _ in IO.lift(Fault.Unless(extent == expected && texture.TextureType is MTLTextureType.k2D, MetalReason.Mismatch, (extent, expected, texture.TextureType)))
           select texture;

    private static IO<Unit> Target(
        CommandScope scope, MPSImage destination, PixelExtent extent, MTLTextureUsage required, (IMTLTexture? Texture, MTLTextureUsage Usage)[] inputs, Func<IMTLTexture, IO<Unit>> encode)
        => (from _ in IO.lift<Unit>(() => inputs.FirstOrDefault(binding => binding.Texture is { } texture && !texture.Supports(scope.Encoder.Device, binding.Usage)) switch {
            ( { } texture, var usage) => Fault.Of(ImagingReason.Unsupported, (texture.Label, texture.TextureType, texture.StorageMode, texture.Usage, Required: usage)),
            _ => unit,
        })
            let target = destination.Texture
            from valid in IO.lift(Fault.Unless(target.Supports(scope.Encoder.Device, MTLTextureUsage.Unknown), ImagingReason.Unsupported, target.Label))
            from encoded in target.StorageMode is MTLStorageMode.Private && target.Usage.HasFlag(required)
                && !inputs.Any(binding => binding.Texture is { } texture && texture.SharesStorage(target))
                ? encode(target)
                : from descriptor in use(() => MTLTextureDescriptor.CreateTexture2DDescriptor(target.PixelFormat, target.Width, target.Height, mipmapped: false))
                  from scratch in use(IO.lift(() => {
                      descriptor.Usage = required;
                      descriptor.StorageMode = MTLStorageMode.Private;
                      return Optional(scope.Encoder.Device.CreateTexture(descriptor)).ToFin(Fault.Of(MetalReason.Refused, (extent, target.PixelFormat, required)));
                  }))
                  from wrapped in scratch.Wrap()
                  from scaled in encode(scratch)
                  from copied in scope.Copy(wrapped, destination, extent)
                  select copied
            select encoded).Bracket();

    private static IO<Option<IMTLTexture>> ExposureHalf(CommandScope scope, Option<PixelPass> exposure)
        => exposure.TraverseM(pass =>
            from image in scope.Image(pass)
            let source = image.Texture
            from valid in IO.lift(Fault.Unless(source.Supports(scope.Encoder.Device, MTLTextureUsage.ShaderRead), ImagingReason.Unsupported, source.Label))
            from half in source is { Width: 1, Height: 1, PixelFormat: MTLPixelFormat.R16Float }
                ? IO.pure(source)
                : from descriptor in use(static () => new MTLTextureDescriptor {
                    TextureType = MTLTextureType.k2D,
                    PixelFormat = MTLPixelFormat.R16Float,
                    Width = 1,
                    Height = 1,
                    Usage = MTLTextureUsage.ShaderRead | MTLTextureUsage.ShaderWrite,
                    StorageMode = MTLStorageMode.Private,
                })
                  from texture in use(IO.lift(() => Optional(scope.Encoder.Device.CreateTexture(descriptor)).ToFin(Fault.Of(MetalReason.Refused, MTLPixelFormat.R16Float))))
                  from wrapped in texture.Wrap()
                  from converted in scope.Dispatch("exposure_half", wrapped, [image])
                  select texture
            select half).As();
}
