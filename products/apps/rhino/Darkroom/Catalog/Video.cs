using System.Numerics;
using Darkroom.Chain;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Warping;
using Wacton.Unicolour;

namespace Darkroom.Catalog;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum<string>]
internal sealed partial class VideoStandard {
    public static readonly VideoStandard Rec601 = new("rec601", YbrConfiguration.Rec601);
    public static readonly VideoStandard Rec709 = new("rec709", YbrConfiguration.Rec709);

    public YbrConfiguration Ybr { get; }

    public Vector3 Luminance => new((float)Ybr.Kr, (float)Ybr.Kg, (float)Ybr.Kb);

    public static Transfer Encoding(PassContext context) => context.Formed ? new Transfer.Linear() : context.Display.Encoding.Transfer;

    public Fin<PixelPass> Decomposed(PixelPass input, PassContext context, Func<PixelPass, Fin<PixelPass>> planes) => Video.Decomposed(input, Ybr, Encoding(context), planes);
}

[ValueObject<int>(
    ConversionToKeyMemberType = ConversionOperatorsGeneration.None, UnsafeConversionToKeyMemberType = ConversionOperatorsGeneration.Implicit, SkipIParsable = true,
    AdditionOperators = OperatorsGeneration.None, SubtractionOperators = OperatorsGeneration.None, MultiplyOperators = OperatorsGeneration.None, DivisionOperators = OperatorsGeneration.None)]
[ValidationError<Fault<DarkroomReason>>]
internal sealed partial class ScanLines {
    static partial void ValidateFactoryArguments(ref Fault<DarkroomReason>? validationError, ref int value)
        => validationError = value >= 1 ? null : Fault.Of(DarkroomReason.LineCount, value);
}

internal sealed record CrtDisplay(
    PhosphorMask Mask, ShortSideLength Pitch, float MaskStrength, ScanLines Lines, bool Interlaced, float ScanlineDepth, float Collapse, float Curvature, float Framing, Timing Timing)
    : IPixelStage<CrtDisplay> {
    private const float NearShare = 0.890909f;

    public static CrtDisplay Default { get; } = new(PhosphorMask.SlotMask, ShortSideLength.Create(8f / ReferenceFrame.Height), 0.8f, ScanLines.Create(480), Interlaced: false, 1f, 0f, 0f, 0f, Timing.Default);

    public static CrtDisplay CathodeRayTube { get; } = Default with {
        Mask = PhosphorMask.ApertureGrille,
        Pitch = ShortSideLength.Create(ReferenceFrame.GreaterSide / 640f),
        MaskStrength = 0.705394f,
        Lines = ScanLines.Create(240),
        ScanlineDepth = 0.5f,
        Glow = ShortSideLength.Create(0.01f * ReferenceFrame.GreaterSide / 3f),
        Curvature = 0.0497677f,
    };

    public static CrtDisplay Scanlines { get; } = Default with { MaskStrength = 0f, ScanlineDepth = 0.4f };

    public static Seq<(string Name, Func<CrtDisplay, CrtDisplay> Look)> Looks { get; } = [(nameof(CathodeRayTube), static _ => CathodeRayTube), (nameof(Scanlines), static _ => Scanlines)];

    public Option<ShortSideLength> Glow { get; init; }

    private bool Lit => MaskStrength is not 0f || ScanlineDepth is not 0f || Collapse is not 0f;

    private Vector2 Scales => new(float.Clamp(2f - 2f * Collapse, 1f / Lines, 1f), float.Max(1f - 2f * Collapse, 1f / Lines));

    public static Fin<Option<PixelPass>> Pass(CrtDisplay state, PixelPass input, PassContext context)
        => !state.Lit && state.Glow.IsNone && state.Curvature is 0f ? Option<PixelPass>.None
            : from glowed in state.Glow.Match(
                  Some: glow => Video.Halation(state.Collapsed(input, context), Lobes(glow.Pixels(context.Extent))),
                  None: () => state.Collapsed(input, context))
              let rastered = state.Lit ? state.Rastered(glowed, context) : glowed
              from glassed in state.Curvature is 0f ? rastered : state.Glass(context.Extent).Map(glass => rastered.Through(glass))
              select Some(glassed);

    private static Seq<(Vector2 Sigma, float Weight)> Lobes(double sigma)
        => [(new Vector2((float)sigma), NearShare), (new Vector2(float.Sqrt(17f), float.Sqrt(2f)) * (float)sigma, 1f - NearShare)];

    private PixelPass Collapsed(PixelPass input, PassContext context)
        => Collapse is 0f ? input
            : input.Through(new CoordinateMap.Planar(
                Matrix3x2.CreateScale(Vector2.One / Scales, context.Extent.Point(new Vector2(0.5f))), Sampling.Linear, (WrapMode.Black, WrapMode.Black)));

    private PixelPass.Positional Rastered(PixelPass input, PassContext context)
        => new(input, new PositionalOperation.Raster(
            Lines, Interlaced, TelevisionSystem.Ntsc.Frame((float)Timing.At(context).TotalSeconds), Scales, Mask, Pitch.Pixels(context.Extent), MaskStrength, ScanlineDepth));

    private Fin<CoordinateMap> Glass(PixelExtent extent)
        => from window in ViewWindow.Centered(2f * extent.Width / int.Max(extent.Width, extent.Height), extent)
           from lens in LensDistortion.Validated(-Curvature, 0d, 0d, 0d, 0d)
           select new LensProfile(lens, 0d, LensDirection.Distort, Framing, new Resampling(Sampling.Linear, WrapMode.Black)).Map(new Projection.Rectilinear(extent, window));
}

internal sealed record AnalogVideo(
    VideoStandard Matrix, ScanLines Lines, float ChromaDelay, float SmearMix, float Ringing, float RingingDelay, float Emboss, float Ghost, float GhostDelay, float CrossColor,
    float LumaNoise, float ChromaNoise, ShortSideLength NoiseLength, float Snow, float SnowDensity, ShortSideLength SnowLength, float Interlace, ShortSideLength JitterPeriod,
    float Wrinkle, ShortSideLength WrinkleHeight, float WrinkleRate, float HeadSwitch, ShortSideLength HeadSwitchHeight, float RollRate, float Hum, float HumRate, int Seed,
    Timing Timing) : IPixelStage<AnalogVideo> {

    // --- [STATE]

    public static AnalogVideo Default { get; } = new(
        VideoStandard.Rec601, ScanLines.Create(480), 0f, 0.3f * 0.25f, 0f, 0f, 0f, 0f, 0f, 0f, 0f, 0f, ShortSideLength.Create(ReferenceFrame.GreaterSide / 40f), 0f, 0f,
        ShortSideLength.Create(0.04f * ReferenceFrame.GreaterSide), 0f, ShortSideLength.Create(1f / 65f), 0f, ShortSideLength.Create(0.15f), 0f, 0f,
        ShortSideLength.Create(0.31f / (32f - 28.8f * 0.5f)), 0f, 0f, 60f / 1001f, 0, Timing.Default);

    public static AnalogVideo ChromaBlur { get; } =
        Default with { ChromaBandwidth = ShortSideLength.Create(128f / ReferenceFrame.Height / 3f), ChromaVertical = ShortSideLength.Create(12.8f / ReferenceFrame.Height / 3f) };

    public static Seq<(string Name, Func<AnalogVideo, AnalogVideo> Look)> Looks { get; } = [(nameof(ChromaBlur), static _ => ChromaBlur)];

    public Option<ShortSideLength> LumaBandwidth { get; init; }
    public Option<ShortSideLength> ChromaBandwidth { get; init; }
    public Option<ShortSideLength> ChromaVertical { get; init; }
    public Option<ShortSideLength> ChromaPitch { get; init; }
    public Option<ShortSideLength> Smear { get; init; }
    public Option<ShortSideLength> Jitter { get; init; }
    public Option<ShortSideLength> Bounce { get; init; }

    private bool Moves => Interlace is not 0f || Jitter.IsSome || Wrinkle is not 0f || HeadSwitch is not 0f || Bounce.IsSome || RollRate is not 0f;

    private bool Speckled => (Snow is not 0f && SnowDensity is not 0f) || Hum is not 0f;

    private bool Filters(PixelExtent extent)
        => LumaBandwidth.IsSome || ChromaBandwidth.IsSome || ChromaVertical.IsSome || ChromaPitch.Exists(pitch => pitch.Pixels(extent) > 1d)
        || ChromaDelay is not 0f || (Smear.IsSome && SmearMix is not 0f) || Ghost is not 0f || CrossColor is not 0f || LumaNoise is not 0f || ChromaNoise is not 0f;

    // --- [PIPELINE]

    public static Fin<Option<PixelPass>> Pass(AnalogVideo state, PixelPass input, PassContext context)
        => (state.Moves, state.Filters(context.Extent), state.Speckled) is (false, false, false) ? Option<PixelPass>.None
            : state.Degraded(input, context, (float)state.Timing.At(context).TotalSeconds).Map(static degraded => Some(degraded));

    private Fin<PixelPass> Degraded(PixelPass input, PassContext context, float now)
        => from synced in Moves ? Synced(input, context.Extent, now) : input
           from signaled in Filters(context.Extent) ? Matrix.Decomposed(synced, context, signal => Signal(signal, context.Extent, now)) : synced
           select Speckled ? Snowed(signaled, context.Extent, now) : signaled;

    // --- [SYNC]

    private Fin<PixelPass> Synced(PixelPass input, PixelExtent extent, float now)
        => from taps in Gaussian.Kernel(Jitter.IsSome ? JitterPeriod.Pixels(extent) * Lines / extent.Height : 0d, 2d)
           let height = extent.Height
           let side = extent.ShortSide
           from offsets in PixelExtent.Validated(1, height)
           let sync = new PixelPass.Generated(offsets, new ProceduralField.VideoSync(
               Lines, Interlace * side, (float)Jitter.Pixels(extent), taps, Wrinkle * side, (float)WrinkleHeight.Pixels(extent), HeadSwitch * side,
               (float)HeadSwitchHeight.Pixels(extent), (float)((1d - Fraction((double)WrinkleRate * now)) * height), (float)Bounce.Pixels(extent),
               NoiseSequence.VideoSync.Seed(Seed, Shot(now))))
           select input.Through(new CoordinateMap.Composed(
               new CoordinateMap.Composed(
                   new CoordinateMap.Planar(Matrix3x2.CreateTranslation(0f, (float)(Fraction((double)RollRate * now) * height)), Sampling.Linear, (WrapMode.Periodic, WrapMode.Periodic)),
                   new CoordinateMap.Offsets(sync, Matrix4x4.CreateScale(0f, 1f, 0f), Sampling.Linear, (WrapMode.Black, WrapMode.Black))),
               new CoordinateMap.Offsets(sync, Matrix4x4.CreateScale(1f, 0f, 0f), Sampling.Linear, (WrapMode.Clamp, WrapMode.Clamp))));

    // --- [SIGNAL]

    private Fin<PixelPass> Signal(PixelPass signal, PixelExtent extent, float now)
        => from crossed in CrossColor is 0f ? signal
            : TelevisionSystem.Ntsc.CrossColor(signal, extent.Width, Lines, TelevisionSystem.Ntsc.Frame(now), CrossColor)
           from noised in this is { LumaNoise: 0f, ChromaNoise: 0f } ? crossed
               : Video.LineNoise(crossed, extent, Lines, NoiseLength.Pixels(extent), LumaNoise, ChromaNoise, NoiseSequence.VideoNoise.Seed(Seed, Shot(now)))
           from luma in Luma(noised, extent, LumaBandwidth.Pixels(extent))
           from chroma in Chroma(noised, extent)
           select (PixelPass)new PixelPass.Positional(
               luma, new PositionalOperation.Channels(chroma, ChannelSource.InputRed, ChannelSource.SourceGreen, ChannelSource.SourceBlue, ChannelSource.InputAlpha));

    private Fin<PixelPass> Luma(PixelPass signal, PixelExtent extent, double sigma)
        => from band in sigma > 0d ? Rows(signal, Gaussian.Kernel(sigma)) : signal
           from smeared in Smear.Filter(_ => SmearMix is not 0f).Map(smear => smear.Pixels(extent)).Match(Some: spread => Rows(band, Video.Echo(spread, spread, SmearMix)), None: () => band)
           from rung in sigma > 0d && Ringing is not 0f
               ? Rows(Derivative(band, [1f, -2f, 1f]), Video.Echo(0d, (double)RingingDelay * extent.ShortSide, 1f)).Map(ring => Added(smeared, ring, (float)(-Ringing * sigma * sigma)))
               : smeared
           from ghosted in Ghosted(sigma > 0d && Emboss is not 0f ? Added(rung, Derivative(band, [-1f, 0f, 1f]), (float)(-Emboss * sigma / 2d)) : rung, extent)
           select ghosted;

    private Fin<PixelPass> Chroma(PixelPass signal, PixelExtent extent)
        => from coarse in ChromaPitch.Map(pitch => pitch.Pixels(extent)).Filter(static pitch => pitch > 1d).Match(
            Some: pitch => new CellGrid(long.Max(1L, long.CreateSaturating(double.Round(extent.Width / pitch, MidpointRounding.ToEven))), extent.Height).Means(signal)
                .Map(PixelPass (cells) => new PixelPass.Filtered(cells, new ImageFilter.Scale(extent, Sampling.Linear))),
            None: () => signal)
           from across in ChromaBandwidth.Match(Some: band => Rows(coarse, Gaussian.Kernel(band.Pixels(extent))), None: () => coarse)
           from down in ChromaVertical.Match(
               Some: band => Gaussian.Kernel(band.Pixels(extent)).Map(PixelPass (taps) => new PixelPass.Filtered(across, new ImageFilter.Separable([1d], taps, WrapMode.Clamp))),
               None: () => across)
           from delayed in ChromaDelay is 0f ? down : Rows(down, Video.Echo(0d, (double)ChromaDelay * extent.ShortSide, 1f))
           from ghosted in Ghosted(delayed, extent)
           select ghosted;

    private Fin<PixelPass> Ghosted(PixelPass plane, PixelExtent extent)
        => Ghost is 0f ? plane : Rows(plane, Video.Echo(0d, (double)GhostDelay * extent.ShortSide, Ghost));

    private static Fin<PixelPass> Rows(PixelPass plane, Fin<ImmutableArray<double>> taps)
        => taps.Map(PixelPass (kernel) => new PixelPass.Filtered(plane, new ImageFilter.Separable(kernel, [1d], WrapMode.Clamp)));

    private static PixelPass.Filtered Derivative(PixelPass plane, ImmutableArray<float> weights)
        => new(plane, new ImageFilter.Convolution(weights.Length, 1, weights, WrapMode.Clamp));

    private static PixelPass Added(PixelPass plane, PixelPass other, float weight)
        => BlendingMode.Add.Composite(plane.Opaque, new PixelPass.Point(other.Opaque, new ColorTransform.Affine(Matrix4x4.CreateScale(new Vector3(weight)))), 1f, []).WithAlpha(plane);

    // --- [SNOW]

    private PixelPass.Positional Snowed(PixelPass input, PixelExtent extent, float now)
        => new(input, new PositionalOperation.Snow(
            Lines, SnowLength.Pixels(extent), Snow, SnowDensity, Hum, Fraction((double)HumRate * now), Matrix.Luminance, NoiseSequence.VideoSnow.Seed(Seed, Shot(now))));

    // --- [TIME]

    private static uint Shot(float now) => BitConverter.SingleToUInt32Bits(now);

    private static double Fraction(double turns) => turns - double.Floor(turns);
}
