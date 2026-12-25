using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using BitFaster.Caching;
using CoreGraphics;
using Foundation;
using Metal;
using MetalFX;
using MetalPerformanceShaders;
using ObjCRuntime;
using Rasm.Imaging;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;

namespace Rasm.Metal.Pipelines;

// --- [TYPES] ---------------------------------------------------------------------------

internal readonly record struct SpatialKey(
    PixelExtent Input, PixelExtent Output, MTLPixelFormat ColorFormat, MTLPixelFormat OutputFormat, MTLFXSpatialScalerColorProcessingMode Mode);

internal readonly record struct TemporalKey(
    PixelExtent Input, PixelExtent Output, MTLPixelFormat ColorFormat, MTLPixelFormat DepthFormat, MTLPixelFormat MotionFormat,
    MTLPixelFormat OutputFormat, bool AutoExposure, Option<MTLPixelFormat> ReactiveFormat);

internal readonly record struct TemporalDenoisedKey(
    TemporalKey Base, MTLPixelFormat DiffuseFormat, MTLPixelFormat SpecularFormat, MTLPixelFormat NormalFormat, MTLPixelFormat RoughnessFormat,
    Option<MTLPixelFormat> HitDistanceFormat, Option<MTLPixelFormat> StrengthFormat, Option<MTLPixelFormat> TransparencyFormat);

internal readonly record struct InterpolationKey(
    PixelExtent Input, PixelExtent Output, MTLPixelFormat ColorFormat, MTLPixelFormat DepthFormat, MTLPixelFormat MotionFormat,
    MTLPixelFormat OutputFormat, Option<MTLPixelFormat> OverlayFormat);

internal sealed class LockedScaler<T>(T scaler) : IDisposable where T : IDisposable {
    internal Lock Gate { get; } = new();
    internal T Scaler { get; } = scaler;
    internal bool HasHistory { get; private set; }

    internal Unit Recorded(IMTLCommandBuffer command) {
        HasHistory = true;
        command.AddCompletedHandler(done => HasHistory &= done.Status is MTLCommandBufferStatus.Completed);
        return unit;
    }

    public void Dispose() => Scaler.Dispose();
}

internal sealed class AccumulatedFrames(Seq<IMTLTexture> prior, Seq<IMTLTexture> next) : IDisposable {
    internal Seq<IMTLTexture> Prior { get; private set; } = prior;
    internal Seq<IMTLTexture> Next { get; private set; } = next;

    internal IMTLTexture Turned() {
        (Prior, Next) = (Next, Prior);
        return Prior[0];
    }

    public void Dispose() => (Prior + Next).Iter(static texture => texture.Dispose());
}

internal sealed unsafe class ScalerCache(IMTLDevice device) : IDisposable {
    private sealed class History : IDisposable {
        internal HistorySlot<TemporalKey, IMTLFXTemporalScaler> Temporal { get; } = new();
        internal HistorySlot<TemporalDenoisedKey, IMTLFXTemporalDenoisedScaler> Denoised { get; } = new();
        internal HistorySlot<InterpolationKey, IMTLFXFrameInterpolator> Interpolated { get; } = new();
        internal HistorySlot<PixelExtent, AccumulatedFrames> Accumulated { get; } = new();

        public void Dispose() {
            using HistorySlot<TemporalKey, IMTLFXTemporalScaler> prior = Temporal;
            using HistorySlot<TemporalDenoisedKey, IMTLFXTemporalDenoisedScaler> denoised = Denoised;
            using HistorySlot<InterpolationKey, IMTLFXFrameInterpolator> interpolated = Interpolated;
            Accumulated.Dispose();
        }
    }

    private sealed class HistorySlot<TKey, T> : IDisposable where TKey : IEquatable<TKey> where T : IDisposable {
        private readonly Lock _gate = new();
        private (TKey Key, Scoped<LockedScaler<T>> Scaler)? _current;

        internal Fin<Lifetime<LockedScaler<T>>> Open(TKey key, Func<TKey, Fin<LockedScaler<T>>> create) {
            lock (_gate)
                return _current is { } held && held.Key.Equals(key) ? held.Scaler.CreateLifetime() : create(key).Map(created => {
                    Scoped<LockedScaler<T>> next = new(created);
                    using Scoped<LockedScaler<T>>? prior = _current?.Scaler;
                    _current = (key, next);
                    return next.CreateLifetime();
                });
        }

        public void Dispose() {
            lock (_gate) {
                using Scoped<LockedScaler<T>>? prior = _current?.Scaler;
                _current = null;
            }
        }
    }

    private delegate void* DescriptorFactory(metal_error** error);

    private readonly IScopedCache<SpatialKey, LockedScaler<IMTLFXSpatialScaler>> _spatial =
        PipelineCache.Scoped<SpatialKey, LockedScaler<IMTLFXSpatialScaler>>(16);
    private readonly ConditionalWeakTable<TemporalHistory, History> _histories = [];

    static ScalerCache() => _ = NativeLibrary.TryLoad(Constants.MetalFXLibrary, out _);

    internal Fin<Lifetime<LockedScaler<IMTLFXSpatialScaler>>> Spatial(SpatialKey key) => PipelineCache.Cached(_spatial, key, CreatedSpatial);

    internal Fin<Lifetime<LockedScaler<IMTLFXTemporalScaler>>> Temporal(TemporalHistory history, TemporalKey key)
        => _histories.GetValue(history, static _ => new()).Temporal.Open(key, CreatedTemporal);

    internal Fin<Lifetime<LockedScaler<IMTLFXTemporalDenoisedScaler>>> TemporalDenoised(TemporalHistory history, TemporalDenoisedKey key)
        => _histories.GetValue(history, static _ => new()).Denoised.Open(key, CreatedTemporalDenoised);

    internal Fin<Lifetime<LockedScaler<IMTLFXFrameInterpolator>>> Interpolated(TemporalHistory history, InterpolationKey key)
        => _histories.GetValue(history, static _ => new()).Interpolated.Open(key, CreatedInterpolator);

    internal Fin<Lifetime<LockedScaler<AccumulatedFrames>>> Accumulated(TemporalHistory history, PixelExtent extent)
        => _histories.GetValue(history, static _ => new()).Accumulated.Open(extent, CreatedFrames);

    private Fin<LockedScaler<AccumulatedFrames>> CreatedFrames(PixelExtent extent) {
        return (Frame(), Frame()).Apply(static (prior, next) => new LockedScaler<AccumulatedFrames>(new AccumulatedFrames(prior, next))).As();

        Fin<Seq<IMTLTexture>> Frame() => Seq(MTLPixelFormat.RGBA16Float, MTLPixelFormat.RGBA16Float, MTLPixelFormat.RG32Uint).Traverse(format => {
            using MTLTextureDescriptor descriptor = new() {
                PixelFormat = format, Width = (nuint)extent.Width, Height = (nuint)extent.Height, Usage = MTLTextureUsage.ShaderRead | MTLTextureUsage.ShaderWrite,
                StorageMode = MTLStorageMode.Private,
            };
            return Optional(device.CreateTexture(descriptor)).ToFin(Fault.Of(MetalReason.Refused, extent));
        }).As().Map(static textures => textures.Strict());
    }

    private Fin<LockedScaler<IMTLFXFrameInterpolator>> CreatedInterpolator(InterpolationKey key)
        => Fault.Unless(MTLFXFrameInterpolatorDescriptor.SupportsDevice(device), MetalReason.Missing, device.Name).Bind(_ => {
            using MTLFXFrameInterpolatorDescriptor descriptor = new() {
                InputWidth = (nuint)key.Input.Width, InputHeight = (nuint)key.Input.Height, OutputWidth = (nuint)key.Output.Width, OutputHeight = (nuint)key.Output.Height,
                ColorTextureFormat = key.ColorFormat, DepthTextureFormat = key.DepthFormat, MotionTextureFormat = key.MotionFormat, OutputTextureFormat = key.OutputFormat,
                UITextureFormat = key.OverlayFormat.IfNone(MTLPixelFormat.Invalid),
            };
            return Locked(descriptor.Create(device), key);
        });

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

    private Fin<LockedScaler<IMTLFXTemporalDenoisedScaler>> CreatedTemporalDenoised(TemporalDenoisedKey key)
        => from supported in Fault.Unless(MTLFXTemporalDenoisedScalerDescriptor.SupportsDevice(device), MetalReason.Missing, device.Name)
           from bounded in InRange(key.Base.Input, key.Base.Output, MTLFXTemporalDenoisedScalerDescriptor.GetSupportedInputContentMinScale(device),
               MTLFXTemporalDenoisedScalerDescriptor.GetSupportedInputContentMaxScale(device))
           from scaler in CreatedDenoised(key)
           select scaler;

    private Fin<LockedScaler<IMTLFXTemporalDenoisedScaler>> CreatedDenoised(TemporalDenoisedKey key) {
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

    public void Dispose() {
        _spatial.Clear();
        _histories.AsIterable().Iter(static pair => pair.Value.Dispose());
        _histories.Clear();
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Upscaling {
    internal static IO<Unit> Encode(CommandScope scope, PixelPass.Upscaled pass, MPSImage source, MPSImage destination)
        => from input in source.Colored
           from output in destination.Colored
           from matched in IO.lift(Fault.Unless(output == pass.Extent && (input == output || pass.Method is not (UpscaleMethod.Interpolated or UpscaleMethod.Accumulated)),
               MetalReason.Mismatch, (input, output, pass.Extent)))
           from encoded in pass.Method switch {
               UpscaleMethod.Spatial spatial => Spatial(scope, source.Texture, destination, input, output, spatial.ColorMode),
               UpscaleMethod.Temporal temporal => Temporal(scope, source.Texture, destination, input, output, temporal.Inputs),
               UpscaleMethod.TemporalDenoised denoised => TemporalDenoised(scope, source.Texture, destination, input, output, denoised.Inputs, denoised.Guides),
               UpscaleMethod.Interpolated interpolated => Interpolated(scope, source.Texture, destination, output, interpolated),
               UpscaleMethod.Accumulated accumulated => Accumulated(scope, source.Texture, destination, output, accumulated),
           }
           select encoded;

    private static IO<Unit> Spatial(CommandScope scope, IMTLTexture source, MPSImage destination, PixelExtent input, PixelExtent output, UpscaleColorMode mode)
        => (from held in IO.lift(() => scope.Encoder.Scalers.Spatial(new SpatialKey(input, output, source.PixelFormat, destination.PixelFormat, mode.Code()))
                .Map(scope.Stream.Resources.Hold))
            let scaler = held.Value.Scaler
            from encoded in Scaled(
                scope, held.Value, destination, output, (scaler.OutputTextureUsage, texture => scaler.OutputTexture = texture),
                [(Some(source), scaler.ColorTextureUsage, texture => scaler.ColorTexture = texture)],
                () => (scaler.InputContentWidth, scaler.InputContentHeight) = ((nuint)input.Width, (nuint)input.Height), scaler.Encode)
            select encoded).Bracket();

    private static IO<Unit> Temporal(CommandScope scope, IMTLTexture source, MPSImage destination, PixelExtent input, PixelExtent output, TemporalInputs inputs)
        => (from tracked in Tracked(scope, source, destination, input, output, inputs)
            from held in IO.lift(() => scope.Encoder.Scalers.Temporal(inputs.History, tracked.Key).Map(scope.Stream.Resources.Hold))
            let scaler = held.Value.Scaler
            from encoded in Scaled(scope, held.Value, destination, output, (scaler.OutputTextureUsage, texture => scaler.OutputTexture = texture), [
                (Some(source), scaler.ColorTextureUsage, texture => scaler.ColorTexture = texture),
                (Some(tracked.Depth), scaler.DepthTextureUsage, texture => scaler.DepthTexture = texture),
                (Some(tracked.Motion), scaler.MotionTextureUsage, texture => scaler.MotionTexture = texture),
                (tracked.Exposure, MTLTextureUsage.ShaderRead, texture => scaler.ExposureTexture = texture),
                (tracked.Reactive, scaler.ReactiveTextureUsage, texture => scaler.ReactiveMaskTexture = texture),
            ], () => {
                (scaler.InputContentWidth, scaler.InputContentHeight) = ((nuint)input.Width, (nuint)input.Height);
                scaler.PreExposure = inputs.PreExposure;
                (scaler.JitterOffsetX, scaler.JitterOffsetY) = (inputs.Jitter.X, inputs.Jitter.Y);
                (scaler.MotionVectorScaleX, scaler.MotionVectorScaleY) = (inputs.MotionScale.X, inputs.MotionScale.Y);
                (scaler.DepthReversed, scaler.Reset) = (inputs.DepthReversed, inputs.Reset || !held.Value.HasHistory);
            }, scaler.Encode, temporal: true)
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
            from held in IO.lift(() => scope.Encoder.Scalers.TemporalDenoised(inputs.History, new TemporalDenoisedKey(
                tracked.Key, diffuse.PixelFormat, specular.PixelFormat, normal.PixelFormat, roughness.PixelFormat,
                hit.Map(static texture => texture.PixelFormat), strength.Map(static texture => texture.PixelFormat), transparency.Map(static texture => texture.PixelFormat)))
                .Map(scope.Stream.Resources.Hold))
            let scaler = held.Value.Scaler
            from encoded in Scaled(scope, held.Value, destination, output, (scaler.OutputTextureUsage, texture => scaler.OutputTexture = texture), [
                (Some(source), scaler.ColorTextureUsage, texture => scaler.ColorTexture = texture),
                (Some(tracked.Depth), scaler.DepthTextureUsage, texture => scaler.DepthTexture = texture),
                (Some(tracked.Motion), scaler.MotionTextureUsage, texture => scaler.MotionTexture = texture),
                (Some(diffuse), scaler.DiffuseAlbedoTextureUsage, texture => scaler.DiffuseAlbedoTexture = texture),
                (Some(specular), scaler.SpecularAlbedoTextureUsage, texture => scaler.SpecularAlbedoTexture = texture),
                (Some(normal), scaler.NormalTextureUsage, texture => scaler.NormalTexture = texture),
                (Some(roughness), scaler.RoughnessTextureUsage, texture => scaler.RoughnessTexture = texture),
                (hit, scaler.SpecularHitDistanceTextureUsage, texture => scaler.SpecularHitDistanceTexture = texture),
                (strength, scaler.DenoiseStrengthMaskTextureUsage, texture => scaler.DenoiseStrengthMaskTexture = texture),
                (transparency, scaler.TransparencyOverlayTextureUsage, texture => scaler.TransparencyOverlayTexture = texture),
                (tracked.Exposure, MTLTextureUsage.ShaderRead, texture => scaler.ExposureTexture = texture),
                (tracked.Reactive, scaler.ReactiveTextureUsage, texture => scaler.ReactiveMaskTexture = texture),
            ], () => {
                scaler.PreExposure = inputs.PreExposure;
                (scaler.JitterOffsetX, scaler.JitterOffsetY) = (inputs.Jitter.X, inputs.Jitter.Y);
                (scaler.MotionVectorScaleX, scaler.MotionVectorScaleY) = (inputs.MotionScale.X, inputs.MotionScale.Y);
                (scaler.DepthReversed, scaler.ShouldResetHistory) = (inputs.DepthReversed, inputs.Reset || !held.Value.HasHistory);
                (scaler.WorldToViewMatrix, scaler.ViewToClipMatrix) = ((NMatrix4)Matrix4x4.Transpose(guides.WorldToView), (NMatrix4)Matrix4x4.Transpose(guides.ViewToClip));
            }, scaler.Encode, temporal: true)
            select encoded).Bracket();

    private static IO<Unit> Interpolated(CommandScope scope, IMTLTexture source, MPSImage destination, PixelExtent output, UpscaleMethod.Interpolated pass)
        => (from depth in scope.Image(pass.Frame.Depth)
            from input in depth.Colored
            from motion in MatchedGuide(scope, pass.Frame.Motion, input)
            from previous in MatchedGuide(scope, pass.Previous, output)
            from overlay in MatchedGuide(scope, pass.Overlay.Map(static shown => shown.Picture), output)
            from held in IO.lift(() => scope.Encoder.Scalers.Interpolated(pass.Frame.History, new InterpolationKey(
                input, output, source.PixelFormat, depth.Texture.PixelFormat, motion.PixelFormat, destination.PixelFormat, overlay.Map(static texture => texture.PixelFormat)))
                .Map(scope.Stream.Resources.Hold))
            let scaler = held.Value.Scaler
            from encoded in Scaled(scope, held.Value, destination, output, (scaler.OutputTextureUsage, texture => scaler.OutputTexture = texture), [
                (Some(source), scaler.ColorTextureUsage, texture => scaler.ColorTexture = texture),
                (Some(previous), scaler.ColorTextureUsage, texture => scaler.PrevColorTexture = texture),
                (Some(depth.Texture), scaler.DepthTextureUsage, texture => scaler.DepthTexture = texture),
                (Some(motion), scaler.MotionTextureUsage, texture => scaler.MotionTexture = texture),
                (overlay, scaler.UITextureUsage, texture => scaler.UiTexture = texture),
            ], () => {
                (scaler.JitterOffsetX, scaler.JitterOffsetY) = (pass.Frame.Jitter.X, pass.Frame.Jitter.Y);
                (scaler.MotionVectorScaleX, scaler.MotionVectorScaleY) = (pass.Frame.MotionScale.X, pass.Frame.MotionScale.Y);
                (scaler.DepthReversed, scaler.ShouldResetHistory) = (pass.Frame.DepthReversed, pass.Frame.Reset || !held.Value.HasHistory);
                (scaler.DeltaTime, scaler.NearPlane, scaler.FarPlane) = ((float)pass.Interval.TotalSeconds, pass.Near, pass.Far);
                (scaler.FieldOfView, scaler.AspectRatio) = ((float)pass.VerticalFieldOfView.Degrees, (float)output.Width / output.Height);
                scaler.UITextureComposited = pass.Overlay.Exists(static shown => shown.Composited);
            }, scaler.Encode, temporal: true)
            select encoded).Bracket();

    private static IO<Unit> Accumulated(CommandScope scope, IMTLTexture source, MPSImage destination, PixelExtent extent, UpscaleMethod.Accumulated pass)
        => (from valid in IO.lift(Fault.Unless(pass.Settings.IsValid && pass.Interval >= NodaTime.Duration.Zero, ImagingReason.Range, (pass.Settings, pass.Interval)))
            from depth in MatchedGuide(scope, pass.Depth, extent)
            from motion in MatchedGuide(scope, pass.Motion, extent)
            from normal in MatchedGuide(scope, pass.Normal, extent)
            from held in IO.lift(() => scope.Encoder.Scalers.Accumulated(pass.History, extent).Map(scope.Stream.Resources.Hold))
            let frames = held.Value.Scaler
            let kernel = Parameters.Of(new metal_accumulation {
                interval = (float)pass.Interval.TotalSeconds, half_life = pass.Reset || !held.Value.HasHistory ? 0f : (float)pass.Settings.HalfLife.TotalSeconds,
                response = (float)pass.Settings.Response.TotalSeconds, clip = pass.Settings.Clip, certainty = pass.Settings.Certainty,
                separation = pass.Settings.Separation, turn = (float)pass.Settings.Turn.Radians,
            }).Called("history_accumulate", 32L)
            from accumulated in kernel.Encode(scope.Stream, IO.lift(() => scope.Encoder.Pipelines.Kernel(kernel.Library, kernel.Function)), frames.Next[0],
                [.. frames.Next.Tail.Map(Some), Some(source), Some(motion), Some(depth), normal, .. frames.Prior.Map(Some)])
            from recorded in IO.lift(() => held.Value.Recorded(scope.Stream.RootCommandBuffer))
            from mean in IO.lift(frames.Turned).Bind(scope.Wrap)
            from shown in scope.Dispatch("present_copy", destination, [mean])
            select shown).Bracket();

    private static IO<(TemporalKey Key, IMTLTexture Depth, IMTLTexture Motion, Option<IMTLTexture> Reactive, Option<IMTLTexture> Exposure)> Tracked(
        CommandScope scope, IMTLTexture source, MPSImage destination, PixelExtent input, PixelExtent output, TemporalInputs inputs)
        => from depth in MatchedGuide(scope, inputs.Depth, input)
           from motion in MatchedGuide(scope, inputs.Motion, input)
           from reactive in MatchedGuide(scope, inputs.Reactive, input)
           from exposure in ExposureHalf(scope, inputs.Exposure)
           select (new TemporalKey(
               input, output, source.PixelFormat, depth.PixelFormat, motion.PixelFormat, destination.PixelFormat,
               inputs.Exposure.IsNone, reactive.Map(static texture => texture.PixelFormat)), depth, motion, reactive, exposure);

    private static IO<Option<IMTLTexture>> MatchedGuide(CommandScope scope, Option<PixelPass> pass, PixelExtent expected) => pass.TraverseM(guide => MatchedGuide(scope, guide, expected)).As();

    private static IO<IMTLTexture> MatchedGuide(CommandScope scope, PixelPass pass, PixelExtent expected)
        => from image in scope.Image(pass)
           from extent in image.Colored
           let texture = image.Texture
           from _ in IO.lift(Fault.Unless(extent == expected && texture.TextureType is MTLTextureType.k2D, MetalReason.Mismatch, (extent, expected, texture.TextureType)))
           select texture;

    private static IO<Unit> Scaled<T>(
        CommandScope scope, LockedScaler<T> held, MPSImage destination, PixelExtent extent, (MTLTextureUsage Usage, Action<IMTLTexture?> Bind) output,
        (Option<IMTLTexture> Texture, MTLTextureUsage Usage, Action<IMTLTexture?> Bind)[] inputs, Action configure, Action<IMTLCommandBuffer> encode, bool temporal = false)
        where T : IDisposable {
        IMTLTexture target = destination.Texture;
        Seq<IMTLTexture> read = toSeq(inputs).Bind(static input => input.Texture.ToSeq()).Strict();
        return from supported in IO.lift(() => toSeq(inputs).Traverse(input => input.Texture.Map(texture => Fault.Unless(texture.Supports(scope.Encoder.Device, input.Usage),
                   ImagingReason.Unsupported, (texture.Label, texture.TextureType, texture.StorageMode, texture.Usage, Required: input.Usage))).IfNone(unit)).As())
               from valid in IO.lift(Fault.Unless(target.Supports(scope.Encoder.Device, MTLTextureUsage.Unknown), ImagingReason.Unsupported, target.Label))
               from encoded in target.StorageMode is MTLStorageMode.Private && target.Usage.HasFlag(output.Usage) && !read.Exists(texture => texture.SharesStorage(target))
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
                ignore(scope.Stream.Settled().Spent(typeof(T).Name, (long)extent.Width * extent.Height));
                ignore(scope.Stream.Resources.Lent(read.Add(written)));
                try {
                    configure();
                    System.Array.ForEach(inputs, static input => input.Bind(input.Texture.ValueUnsafe()));
                    output.Bind(written);
                    encode(scope.Stream.RootCommandBuffer);
                    return temporal ? Submitted() : unit;
                } finally {
                    System.Array.ForEach(inputs, static input => input.Bind(null));
                    output.Bind(null);
                }
            }
        }

        Unit Submitted() {
            ignore(held.Recorded(scope.Stream.RootCommandBuffer));
            scope.Stream.CommitAndContinue();
            return unit;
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
