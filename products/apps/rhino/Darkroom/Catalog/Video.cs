using System.Numerics;
using System.Runtime.InteropServices;
using Darkroom.Chain;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Warping;
using Wacton.Unicolour;

namespace Darkroom.Catalog;

// --- [MODELS] --------------------------------------------------------------------------

[StructLayout(LayoutKind.Sequential)]
internal readonly record struct VideoSync(
    float Interlace, float Jitter, float Wrinkle, float WrinkleBand, float Switching, float SwitchBand, float Crest, float Bounce, int Lines, int Seed, uint Period, uint Stream);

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
    static partial void ValidateFactoryArguments(ref Fault<DarkroomReason>? validationError, ref int value) =>
        validationError = value >= 1 ? null : Fault.Of(DarkroomReason.Invalid, value);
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

    private Vector2 Scales =>
        (2f * Collapse, 1f / Lines) switch {
            var (collapse, line) => new(float.Min(1f, float.Max(2f - collapse, line)), float.Max(1f - collapse, line)),
        };

    public static Fin<Option<PixelPass>> Pass(CrtDisplay state, PixelPass input, PassContext context) =>
        !state.Lit && state.Glow.IsNone && state.Curvature is 0f ? Option<PixelPass>.None
            : from glowed in state.Glow.Match<Fin<PixelPass>>(
                  Some: glow => Video.Halation(state.Collapsed(input, context), Lobes(glow.Pixels(context.Extent))),
                  None: () => state.Collapsed(input, context))
              let rastered = state.Lit ? state.Rastered(glowed, context) : glowed
              from glassed in state.Curvature is 0f ? rastered : state.Glass(context.Extent).Map(glass => rastered.Through(glass))
              select Some(glassed);

    private static Seq<(Vector2 Sigma, float Weight)> Lobes(double sigma) =>
        [(new Vector2((float)sigma), NearShare), (new Vector2(float.Sqrt(17f), float.Sqrt(2f)) * (float)sigma, 1f - NearShare)];

    private PixelPass Collapsed(PixelPass input, PassContext context) =>
        Collapse is 0f ? input
            : input.Through(new CoordinateMap.Planar(
                Matrix3x2.CreateScale(Vector2.One / Scales, context.Extent.Point(new Vector2(0.5f))), Sampling.Linear, (WrapMode.Black, WrapMode.Black)));

    private PixelPass Rastered(PixelPass input, PassContext context) =>
        new PixelPass.Positional(input, new PositionalOperation.Raster(
            Lines, Interlaced, TelevisionSystem.Ntsc.Frame((float)Timing.At(context).TotalSeconds), Scales, Mask, Pitch.Pixels(context.Extent), MaskStrength, ScanlineDepth));

    private Fin<CoordinateMap> Glass(PixelExtent extent) =>
        ViewWindow.Centered(2f * extent.Width / int.Max(extent.Width, extent.Height), extent).Map(window =>
            new LensProfile(new LensDistortion(-Curvature, 0d, 0d, 0d, 0d), 0d, LensDirection.Distort, Framing, new Resampling(Sampling.Linear, WrapMode.Black))
                .Map(new Projection.Rectilinear(extent, window)));
}

internal sealed record AnalogVideo(
    VideoStandard Matrix, ScanLines Lines, float ChromaDelay, float SmearMix, float Ringing, float RingingDelay, float Emboss, float Ghost, float GhostDelay, float CrossColor,
    float LumaNoise, float ChromaNoise, ShortSideLength NoiseLength, float Snow, float SnowDensity, ShortSideLength SnowLength, float Interlace, ShortSideLength JitterPeriod,
    float Wrinkle, ShortSideLength WrinkleHeight, float WrinkleRate, float HeadSwitch, ShortSideLength HeadSwitchHeight, float RollRate, float Hum, float HumRate, int Seed,
    Timing Timing) : IPixelStage<AnalogVideo> {

    // --- [STATE]

    private const uint Stream = 2u;
    private const uint NoiseStream = 23u;
    private const uint SnowStream = 24u;

    public static AnalogVideo Default { get; } = new(
        VideoStandard.Rec601, ScanLines.Create(480), 0f, 0.3f * 0.25f, 0f, 0f, 0f, 0f, 0f, 0f, 0f, 0f, ShortSideLength.Create(ReferenceFrame.GreaterSide / 40f), 0f, 0f,
        ShortSideLength.Create(0.04f * ReferenceFrame.GreaterSide), 0f, ShortSideLength.Create(1f / 65f), 0f, ShortSideLength.Create(0.15f), 0f, 0f,
        ShortSideLength.Create(0.31f / (32f - (28.8f * 0.5f))), 0f, 0f, 60f / 1001f, 0, Timing.Default);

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

    private bool Filters(PixelExtent extent) =>
        LumaBandwidth.IsSome || ChromaBandwidth.IsSome || ChromaVertical.IsSome || ChromaPitch.Exists(pitch => pitch.Pixels(extent) > 1d)
        || ChromaDelay is not 0f || (Smear.IsSome && SmearMix is not 0f) || Ghost is not 0f || CrossColor is not 0f || LumaNoise is not 0f || ChromaNoise is not 0f;

    // --- [PIPELINE]

    public static Fin<Option<PixelPass>> Pass(AnalogVideo state, PixelPass input, PassContext context) =>
        (state.Moves, state.Filters(context.Extent), state.Speckled) is (false, false, false) ? Option<PixelPass>.None
            : from synced in state.Moves ? state.Synced(input, context) : input
              from signaled in state.Filters(context.Extent) ? state.Matrix.Decomposed(synced, context, signal => state.Signal(signal, context)) : synced
              select Some(state.Speckled ? state.Snowed(signaled, context) : signaled);

    // --- [SYNC]

    private Fin<PixelPass> Synced(PixelPass input, PassContext context) =>
        from taps in Gaussian.Kernel(Jitter.IsSome ? JitterPeriod.Pixels(context.Extent) * Lines / context.Extent.Height : 0d, 2d)
        from table in KernelTables.Data(toSeq(taps).Map(static tap => new Vector4((float)tap, 0f, 0f, 0f)))
        let height = context.Extent.Height
        let side = context.Extent.ShortSide
        let sync = new PixelPass.Kernel(
            new PixelKernel<VideoSync>(new VideoSync(
                Interlace * side, (float)Jitter.Pixels(context.Extent), Wrinkle * side, (float)WrinkleHeight.Pixels(context.Extent), HeadSwitch * side,
                (float)HeadSwitchHeight.Pixels(context.Extent), (float)((1d - Fraction((double)WrinkleRate * Now(context))) * height), (float)Bounce.Pixels(context.Extent), Lines, Seed, Shot(context), Stream)),
            [table], context.Extent)
        select input.Through(new CoordinateMap.Composed(
            new CoordinateMap.Composed(
                new CoordinateMap.Planar(Matrix3x2.CreateTranslation(0f, (float)(Fraction((double)RollRate * Now(context)) * height)), Sampling.Linear, (WrapMode.Periodic, WrapMode.Periodic)),
                new CoordinateMap.Offsets(Routed(sync, new Matrix4x4(0f, 0f, 0f, 0f, 0f, 1f, 0f, 0f, 0f, 0f, 0f, 0f, 0f, 0f, 0f, 1f)), Sampling.Linear, (WrapMode.Black, WrapMode.Black))),
            new CoordinateMap.Offsets(Routed(sync, new Matrix4x4(1f, 0f, 0f, 0f, 0f, 0f, 0f, 0f, 0f, 0f, 0f, 0f, 0f, 0f, 0f, 1f)), Sampling.Linear, (WrapMode.Clamp, WrapMode.Clamp))));

    private static PixelPass Routed(PixelPass sync, Matrix4x4 channels) => new PixelPass.Point(sync, new ColorTransform.Affine(channels));

    // --- [SIGNAL]

    private Fin<PixelPass> Signal(PixelPass signal, PassContext context) =>
        from crossed in CrossColor is 0f ? signal
            : TelevisionSystem.Ntsc.CrossColor(signal, context.Extent.Width, Lines, TelevisionSystem.Ntsc.Frame(Now(context)), CrossColor)
        from noised in this is { LumaNoise: 0f, ChromaNoise: 0f } ? crossed
            : Video.LineNoise(crossed, context.Extent, Lines, NoiseLength.Pixels(context.Extent), LumaNoise, ChromaNoise, new HashSeed(Seed, Shot(context), NoiseStream))
        from luma in Luma(noised, context.Extent)
        from chroma in Chroma(noised, context.Extent)
        select (PixelPass)new PixelPass.Positional(
            luma, new PositionalOperation.Channels(Some(chroma), ChannelSource.InputRed, ChannelSource.SourceGreen, ChannelSource.SourceBlue, ChannelSource.InputAlpha));

    private Fin<PixelPass> Luma(PixelPass signal, PixelExtent extent) =>
        LumaBandwidth.Pixels(extent) switch {
            var sigma =>
                from band in sigma > 0d ? Rows(signal, Gaussian.Kernel(sigma)) : signal
                from ring in sigma > 0d && Ringing is not 0f
                    ? Rows(Derivative(band, [1f, -2f, 1f]), Video.Echo(0d, (double)RingingDelay * extent.ShortSide, 1f)).Map(static echoed => Some(echoed))
                    : Option<PixelPass>.None
                from smeared in Smear.Filter(_ => SmearMix is not 0f).Match<Fin<PixelPass>>(
                    Some: smear => smear.Pixels(extent) switch { var spread => Rows(band, Video.Echo(spread, spread, SmearMix)) },
                    None: () => band)
                let relief = sigma > 0d && Emboss is not 0f ? Some(Derivative(band, [-1f, 0f, 1f])) : None
                let rung = ring.Fold(smeared, (sum, plane) => Added(sum, plane, (float)(-Ringing * sigma * sigma)))
                let raised = relief.Fold(rung, (sum, plane) => Added(sum, plane, (float)(-Emboss * sigma / 2d)))
                from ghosted in Ghosted(raised, extent)
                select ghosted,
        };

    private Fin<PixelPass> Chroma(PixelPass signal, PixelExtent extent) =>
        from coarse in ChromaPitch.Map(pitch => pitch.Pixels(extent)).Filter(static pitch => pitch > 1d).Match<Fin<PixelPass>>(
            Some: pitch => new CellGrid(long.Max(1L, (long)double.Round(extent.Width / pitch, MidpointRounding.ToEven)), extent.Height).Means(signal)
                .Map(PixelPass (cells) => new PixelPass.Filtered(cells, new ImageFilter.Scale(extent, Sampling.Linear))),
            None: () => signal)
        from across in ChromaBandwidth.Match<Fin<PixelPass>>(Some: band => Rows(coarse, Gaussian.Kernel(band.Pixels(extent))), None: () => coarse)
        from down in ChromaVertical.Match<Fin<PixelPass>>(
            Some: band => Gaussian.Kernel(band.Pixels(extent)).Map(PixelPass (taps) => new PixelPass.Filtered(across, new ImageFilter.Separable([1d], taps, WrapMode.Clamp))),
            None: () => across)
        from delayed in ChromaDelay is 0f ? down : Rows(down, Video.Echo(0d, (double)ChromaDelay * extent.ShortSide, 1f))
        from ghosted in Ghosted(delayed, extent)
        select ghosted;

    private Fin<PixelPass> Ghosted(PixelPass plane, PixelExtent extent) =>
        Ghost is 0f ? plane : Rows(plane, Video.Echo(0d, (double)GhostDelay * extent.ShortSide, Ghost));

    private static Fin<PixelPass> Rows(PixelPass plane, Fin<ImmutableArray<double>> taps) =>
        taps.Map(PixelPass (kernel) => new PixelPass.Filtered(plane, new ImageFilter.Separable(kernel, [1d], WrapMode.Clamp)));

    private static PixelPass Derivative(PixelPass plane, ImmutableArray<float> weights) =>
        new PixelPass.Filtered(plane, new ImageFilter.Convolution(weights.Length, 1, weights, WrapMode.Clamp));

    private static PixelPass Added(PixelPass plane, PixelPass other, float weight) =>
        new PixelPass.Positional(
            BlendingMode.Add.Composite(plane.Opaque, new PixelPass.Point(other.Opaque, new ColorTransform.Affine(Matrix4x4.CreateScale(new Vector3(weight)))), 1f, []),
            new PositionalOperation.Channels(Some(plane), ChannelSource.InputRed, ChannelSource.InputGreen, ChannelSource.InputBlue, ChannelSource.SourceAlpha));

    // --- [SNOW]

    private PixelPass Snowed(PixelPass input, PassContext context) =>
        new PixelPass.Positional(input, new PositionalOperation.Snow(
            Lines, SnowLength.Pixels(context.Extent), Snow, SnowDensity, Hum, Fraction((double)HumRate * Now(context)), Matrix.Luminance, new HashSeed(Seed, Shot(context), SnowStream)));

    // --- [TIME]

    private float Now(PassContext context) => (float)Timing.At(context).TotalSeconds;

    private uint Shot(PassContext context) => BitConverter.SingleToUInt32Bits(Now(context));

    private static double Fraction(double turns) => turns - double.Floor(turns);
}
