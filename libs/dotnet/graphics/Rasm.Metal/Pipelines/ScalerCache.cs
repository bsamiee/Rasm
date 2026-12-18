using System.Numerics;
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

namespace Rasm.Metal.Pipelines;

// --- [MODELS] --------------------------------------------------------------------------

internal readonly record struct SpatialKey(
    PixelExtent Input, PixelExtent Output, MTLPixelFormat ColorFormat, MTLPixelFormat OutputFormat, MTLFXSpatialScalerColorProcessingMode Mode);

internal readonly record struct TemporalKey(
    TemporalHistory History, PixelExtent Input, PixelExtent Output, MTLPixelFormat ColorFormat, MTLPixelFormat DepthFormat, MTLPixelFormat MotionFormat,
    MTLPixelFormat OutputFormat, bool AutoExposure, Option<MTLPixelFormat> ReactiveFormat);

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

    internal IO<Lifetime<LockedScaler<IMTLFXSpatialScaler>>> Spatial(SpatialKey key) => use(IO.lift(() => PipelineCache.Cached(_spatial, key, CreatedSpatial)));

    internal IO<Lifetime<LockedScaler<IMTLFXTemporalScaler>>> Temporal(TemporalKey key) => use(IO.lift(() => PipelineCache.Cached(_temporal, key, CreatedTemporal)));

    internal IO<Lifetime<LockedScaler<IMTLFXTemporalDenoisedScaler>>> TemporalDenoised(TemporalDenoisedKey key)
        => use(IO.lift(() => PipelineCache.Cached(_temporalDenoised, key, made =>
            from supported in Fault.Unless(MTLFXTemporalDenoisedScalerDescriptor.SupportsDevice(device), MetalReason.Missing, device.Name)
            from bounded in InRange(
                made.Base.Input, made.Base.Output, MTLFXTemporalDenoisedScalerDescriptor.GetSupportedInputContentMinScale(device),
                MTLFXTemporalDenoisedScalerDescriptor.GetSupportedInputContentMaxScale(device))
            from scaler in CreatedTemporalDenoised(made)
            select scaler)));

    private Fin<LockedScaler<IMTLFXSpatialScaler>> CreatedSpatial(SpatialKey key)
        => Fault.Unless(MTLFXSpatialScalerDescriptor.SupportsDevice(device), MetalReason.Missing, device.Name)
            .Bind(_ => Descriptor<MTLFXSpatialScalerDescriptor>(NativeMethods.metal_fx_spatial_descriptor_create, key)).Bind(made => {
                using MTLFXSpatialScalerDescriptor descriptor = made;
                (descriptor.InputWidth, descriptor.InputHeight) = ((nuint)key.Input.Width, (nuint)key.Input.Height);
                (descriptor.OutputWidth, descriptor.OutputHeight) = ((nuint)key.Output.Width, (nuint)key.Output.Height);
                (descriptor.ColorTextureFormat, descriptor.OutputTextureFormat) = (key.ColorFormat, key.OutputFormat);
                descriptor.ColorProcessingMode = key.Mode;
                return Locked(descriptor.Create(device), key);
            });

    private Fin<LockedScaler<IMTLFXTemporalScaler>> CreatedTemporal(TemporalKey key)
        => (from supported in Fault.Unless(MTLFXTemporalScalerDescriptor.SupportsDevice(device), MetalReason.Missing, device.Name)
            from bounded in InRange(key.Input, key.Output, MTLFXTemporalScalerDescriptor.GetSupportedInputContentMinScale(device),
                MTLFXTemporalScalerDescriptor.GetSupportedInputContentMaxScale(device))
            from descriptor in Descriptor<MTLFXTemporalScalerDescriptor>(NativeMethods.metal_fx_temporal_descriptor_create, key)
            select descriptor).Bind(made => {
                using MTLFXTemporalScalerDescriptor descriptor = made;
                (descriptor.InputWidth, descriptor.InputHeight) = ((nuint)key.Input.Width, (nuint)key.Input.Height);
                (descriptor.OutputWidth, descriptor.OutputHeight) = ((nuint)key.Output.Width, (nuint)key.Output.Height);
                (descriptor.ColorTextureFormat, descriptor.OutputTextureFormat) = (key.ColorFormat, key.OutputFormat);
                (descriptor.DepthTextureFormat, descriptor.MotionTextureFormat) = (key.DepthFormat, key.MotionFormat);
                (descriptor.AutoExposureEnabled, descriptor.RequiresSynchronousInitialization) = (key.AutoExposure, true);
                (descriptor.ReactiveMaskTextureEnabled, descriptor.ReactiveMaskTextureFormat) = (key.ReactiveFormat.IsSome, key.ReactiveFormat.IfNone(MTLPixelFormat.Invalid));
                return Locked(descriptor.Create(device), key);
            });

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

    private delegate void* DescriptorFactory(metal_error** error);

    private static Fin<T> Descriptor<T>(DescriptorFactory create, object key) where T : NSObject
        => Denoiser.Called(error => {
            Option<T> made = Optional(Runtime.GetNSObject<T>((nint)create(error), owns: true));
            return (made.IsSome ? metal_status.done : metal_status.failed, made);
        }, key).Bind(made => made.ToFin(Fault.Of(MetalReason.Refused, key)));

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
           from encoded in pass.Method switch {
               UpscaleMethod.Spatial spatial => Spatial(scope, source.Texture, destination, input, output, spatial.ColorMode),
               UpscaleMethod.Temporal temporal => Temporal(scope, source.Texture, destination, input, output, temporal.Inputs),
               UpscaleMethod.TemporalDenoised denoised => TemporalDenoised(scope, source.Texture, destination, input, output, denoised.Inputs, denoised.Guides),
           }
           select encoded;

    private static IO<Unit> Spatial(CommandScope scope, IMTLTexture source, MPSImage destination, PixelExtent input, PixelExtent output, UpscaleColorMode mode)
        => (from held in scope.Encoder.Scalers.Spatial(new SpatialKey(input, output, source.PixelFormat, destination.PixelFormat, mode.Code()))
            let scaler = held.Value.Scaler
            from encoded in Scaled(
                scope, held.Value, destination, output, (scaler.OutputTextureUsage, texture => scaler.OutputTexture = texture),
                [(source, scaler.ColorTextureUsage, texture => scaler.ColorTexture = texture)],
                () => (scaler.InputContentWidth, scaler.InputContentHeight) = ((nuint)input.Width, (nuint)input.Height), scaler.Encode)
            select encoded).Bracket();

    private static IO<Unit> Temporal(CommandScope scope, IMTLTexture source, MPSImage destination, PixelExtent input, PixelExtent output, TemporalInputs inputs)
        => (from tracked in Tracked(scope, source, destination, input, output, inputs)
            from held in scope.Encoder.Scalers.Temporal(tracked.Key)
            let scaler = held.Value.Scaler
            from encoded in Scaled(scope, held.Value, destination, output, (scaler.OutputTextureUsage, texture => scaler.OutputTexture = texture), [
                (source, scaler.ColorTextureUsage, texture => scaler.ColorTexture = texture),
                (tracked.Depth, scaler.DepthTextureUsage, texture => scaler.DepthTexture = texture),
                (tracked.Motion, scaler.MotionTextureUsage, texture => scaler.MotionTexture = texture),
                (tracked.Exposure, MTLTextureUsage.ShaderRead, texture => scaler.ExposureTexture = texture),
                (tracked.Reactive, scaler.ReactiveTextureUsage, texture => scaler.ReactiveMaskTexture = texture),
            ], () => {
                (scaler.InputContentWidth, scaler.InputContentHeight) = ((nuint)input.Width, (nuint)input.Height);
                scaler.PreExposure = inputs.PreExposure;
                (scaler.JitterOffsetX, scaler.JitterOffsetY) = (inputs.Jitter.X, inputs.Jitter.Y);
                (scaler.MotionVectorScaleX, scaler.MotionVectorScaleY) = (inputs.MotionScale.X, inputs.MotionScale.Y);
                (scaler.DepthReversed, scaler.Reset) = (inputs.DepthReversed, inputs.Reset);
            }, scaler.Encode)
            select encoded).Bracket();

    private static IO<Unit> TemporalDenoised(
        CommandScope scope, IMTLTexture source, MPSImage destination, PixelExtent input, PixelExtent output, TemporalInputs inputs, TemporalDenoiseGuides guides)
        => (from tracked in Tracked(scope, source, destination, input, output, inputs)
            from diffuse in MatchedGuide(scope, guides.DiffuseAlbedo, input)
            from specular in MatchedGuide(scope, guides.SpecularAlbedo, input)
            from normal in MatchedGuide(scope, guides.Normal, input)
            from roughness in MatchedGuide(scope, guides.Roughness, input)
            from hit in MatchedGuide(scope, guides.SpecularHitDistance, input)
            from strength in MatchedGuide(scope, guides.DenoiseStrength, input)
            from transparency in MatchedGuide(scope, guides.TransparencyOverlay, input)
            from held in scope.Encoder.Scalers.TemporalDenoised(new TemporalDenoisedKey(
                tracked.Key, diffuse.PixelFormat, specular.PixelFormat, normal.PixelFormat, roughness.PixelFormat,
                hit.Map(static texture => texture.PixelFormat), strength.Map(static texture => texture.PixelFormat), transparency.Map(static texture => texture.PixelFormat)))
            let scaler = held.Value.Scaler
            from encoded in Scaled(scope, held.Value, destination, output, (scaler.OutputTextureUsage, texture => scaler.OutputTexture = texture), [
                (source, scaler.ColorTextureUsage, texture => scaler.ColorTexture = texture),
                (tracked.Depth, scaler.DepthTextureUsage, texture => scaler.DepthTexture = texture),
                (tracked.Motion, scaler.MotionTextureUsage, texture => scaler.MotionTexture = texture),
                (diffuse, scaler.DiffuseAlbedoTextureUsage, texture => scaler.DiffuseAlbedoTexture = texture),
                (specular, scaler.SpecularAlbedoTextureUsage, texture => scaler.SpecularAlbedoTexture = texture),
                (normal, scaler.NormalTextureUsage, texture => scaler.NormalTexture = texture),
                (roughness, scaler.RoughnessTextureUsage, texture => scaler.RoughnessTexture = texture),
                (hit.ValueUnsafe(), scaler.SpecularHitDistanceTextureUsage, texture => scaler.SpecularHitDistanceTexture = texture),
                (strength.ValueUnsafe(), scaler.DenoiseStrengthMaskTextureUsage, texture => scaler.DenoiseStrengthMaskTexture = texture),
                (transparency.ValueUnsafe(), scaler.TransparencyOverlayTextureUsage, texture => scaler.TransparencyOverlayTexture = texture),
                (tracked.Exposure, MTLTextureUsage.ShaderRead, texture => scaler.ExposureTexture = texture),
                (tracked.Reactive, scaler.ReactiveTextureUsage, texture => scaler.ReactiveMaskTexture = texture),
            ], () => {
                scaler.PreExposure = inputs.PreExposure;
                (scaler.JitterOffsetX, scaler.JitterOffsetY) = (inputs.Jitter.X, inputs.Jitter.Y);
                (scaler.MotionVectorScaleX, scaler.MotionVectorScaleY) = (inputs.MotionScale.X, inputs.MotionScale.Y);
                (scaler.DepthReversed, scaler.ShouldResetHistory) = (inputs.DepthReversed, inputs.Reset);
                (scaler.WorldToViewMatrix, scaler.ViewToClipMatrix) = ((NMatrix4)Matrix4x4.Transpose(guides.WorldToView), (NMatrix4)Matrix4x4.Transpose(guides.ViewToClip));
            }, scaler.Encode)
            select encoded).Bracket();

    private static IO<(TemporalKey Key, IMTLTexture Depth, IMTLTexture Motion, IMTLTexture? Reactive, IMTLTexture? Exposure)> Tracked(
        CommandScope scope, IMTLTexture source, MPSImage destination, PixelExtent input, PixelExtent output, TemporalInputs inputs)
        => from depth in MatchedGuide(scope, inputs.Depth, input)
           from motion in MatchedGuide(scope, inputs.Motion, input)
           from reactive in MatchedGuide(scope, inputs.Reactive, input)
           from exposure in ExposureHalf(scope, inputs.Exposure)
           select (new TemporalKey(
               inputs.History, input, output, source.PixelFormat, depth.PixelFormat, motion.PixelFormat, destination.PixelFormat,
               inputs.Exposure.IsNone, reactive.Map(static texture => texture.PixelFormat)), depth, motion, reactive.ValueUnsafe(), exposure.ValueUnsafe());

    private static IO<Option<IMTLTexture>> MatchedGuide(CommandScope scope, Option<PixelPass> pass, PixelExtent expected) => pass.TraverseM(guide => MatchedGuide(scope, guide, expected)).As();

    private static IO<IMTLTexture> MatchedGuide(CommandScope scope, PixelPass pass, PixelExtent expected)
        => from image in scope.Image(pass)
           from extent in image.Colored
           let texture = image.Texture
           from _ in IO.lift(Fault.Unless(extent == expected && texture.TextureType is MTLTextureType.k2D, MetalReason.Mismatch, (extent, expected, texture.TextureType)))
           select texture;

    private static IO<Unit> Scaled<T>(
        CommandScope scope, LockedScaler<T> held, MPSImage destination, PixelExtent extent, (MTLTextureUsage Usage, Action<IMTLTexture?> Bind) output,
        (IMTLTexture? Texture, MTLTextureUsage Usage, Action<IMTLTexture?> Bind)[] inputs, Action configure, Action<IMTLCommandBuffer> encode) where T : IDisposable {
        IMTLTexture target = destination.Texture;
        return from supported in IO.lift<Unit>(() => inputs.FirstOrDefault(input => input.Texture is { } texture && !texture.Supports(scope.Encoder.Device, input.Usage)) switch {
            ( { } texture, var usage, _) => Fault.Of(ImagingReason.Unsupported, (texture.Label, texture.TextureType, texture.StorageMode, texture.Usage, Required: usage)),
            _ => unit,
        })
               from valid in IO.lift(Fault.Unless(target.Supports(scope.Encoder.Device, MTLTextureUsage.Unknown), ImagingReason.Unsupported, target.Label))
               from encoded in target.StorageMode is MTLStorageMode.Private && target.Usage.HasFlag(output.Usage)
                   && !inputs.Any(input => input.Texture is { } texture && texture.SharesStorage(target))
                   ? IO.lift(() => Encoded(target))
                   : from scratch in scope.Rented(() => new() {
                       PixelFormat = target.PixelFormat, Width = target.Width, Height = target.Height, Usage = output.Usage, StorageMode = MTLStorageMode.Private,
                   })
                     from wrapped in scope.Wrap(scratch)
                     from scaled in IO.lift(() => Encoded(scratch))
                     from copied in scope.Copy(wrapped, destination, extent)
                     select copied
               select encoded;

        Unit Encoded(IMTLTexture written) {
            lock (held.Gate) {
                ignore(scope.Stream.Settled().Spent((long)extent.Width * extent.Height));
                ignore(scope.Stream.Claim.Lent(inputs.Select(static input => input.Texture).Append(written)));
                try {
                    configure();
                    System.Array.ForEach(inputs, static input => input.Bind(input.Texture));
                    output.Bind(written);
                    encode(scope.Stream.RootCommandBuffer);
                    return unit;
                } finally {
                    System.Array.ForEach(inputs, static input => input.Bind(null));
                    output.Bind(null);
                }
            }
        }
    }

    private static IO<Option<IMTLTexture>> ExposureHalf(CommandScope scope, Option<PixelPass> exposure)
        => exposure.TraverseM(pass =>
            from image in scope.Image(pass)
            let source = image.Texture
            from valid in IO.lift(Fault.Unless(source.Supports(scope.Encoder.Device, MTLTextureUsage.ShaderRead), ImagingReason.Unsupported, source.Label))
            from half in source is { Width: 1, Height: 1, PixelFormat: MTLPixelFormat.R16Float }
                ? IO.pure(source)
                : from texture in scope.Rented(static () => new() {
                    PixelFormat = MTLPixelFormat.R16Float, Width = 1, Height = 1, Usage = MTLTextureUsage.ShaderRead | MTLTextureUsage.ShaderWrite,
                    StorageMode = MTLStorageMode.Private,
                })
                  from wrapped in scope.Wrap(texture)
                  from converted in scope.Dispatch("exposure_half", wrapped, [image])
                  select texture
            select half).As();
}
