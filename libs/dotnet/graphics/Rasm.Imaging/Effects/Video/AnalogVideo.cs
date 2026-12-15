using System.ComponentModel;
using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects.Parameters;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Warping;

namespace Rasm.Imaging.Effects.Video;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record AnalogSync(
    [property: Description("Sideways shift of odd lines as a share of the short side")] float Interlace,
    [property: Description("Span of neighboring lines that jitter together")] ShortSideLength JitterPeriod,
    [property: Description("Sideways shift at the crest of a wrinkle as a share of the short side")] float Wrinkle,
    [property: Description("Height a wrinkle fades over from its crest")] ShortSideLength WrinkleHeight,
    [property: Description("Wrinkles passing down the picture per second")] float WrinkleRate,
    [property: Description("Sideways shift at the bottom edge where the heads switch, as a share of the short side")] float HeadSwitch,
    [property: Description("Height of the band at the bottom edge where the heads switch")] ShortSideLength HeadSwitchHeight,
    [property: Description("Rolls of the picture per second")] float RollRate) {
    public static AnalogSync Default { get; } = new(0f, ShortSideLength.Create(1f / 65f), 0f, ShortSideLength.Create(0.15f), 0f, 0f, ShortSideLength.Create(0.31f / 17.6f), 0f);

    [Description("Farthest a line jitters sideways")]
    public Option<ShortSideLength> Jitter { get; init; }

    [Description("Farthest the picture bounces up or down each frame")]
    public Option<ShortSideLength> Bounce { get; init; }

    public bool Moves => Interlace is not 0f || Jitter.IsSome || Wrinkle is not 0f || HeadSwitch is not 0f || Bounce.IsSome || RollRate is not 0f;
}

public sealed record AnalogLuma(
    [property: Description("Share of luma a smear trails behind it")] float SmearMix,
    [property: Description("Strength of overshoot beside luma edges")] float Ringing,
    [property: Description("Ringing delay as a share of the short side")] float RingingDelay,
    [property: Description("Strength of relief along luma edges")] float Emboss) {
    public static AnalogLuma Default { get; } = new(0.075f, 0f, 0f, 0f);

    [Description("Blur of luma along each line, which ringing and emboss need")]
    public Option<ShortSideLength> Bandwidth { get; init; }

    [Description("Length a smear trails along each line")]
    public Option<ShortSideLength> Smear { get; init; }

    public bool Filters => Bandwidth.IsSome || (Smear.IsSome && SmearMix is not 0f);
}

public sealed record AnalogChroma(
    [property: Description("Chroma delay as a share of the short side")] float Delay,
    [property: Description("Share of fine luma detail leaking into chroma as color fringes")] float CrossColor) {
    public static AnalogChroma Default { get; } = new(0f, 0f);

    [Description("Blur of chroma along each line")]
    public Option<ShortSideLength> Bandwidth { get; init; }

    [Description("Blur of chroma across lines")]
    public Option<ShortSideLength> Vertical { get; init; }

    [Description("Width of the cells chroma averages over along each line")]
    public Option<ShortSideLength> Pitch { get; init; }

    public bool Filters(PixelExtent extent)
        => Bandwidth.IsSome || Vertical.IsSome || Pitch.Exists(pitch => pitch.Pixels(extent) > 1d) || Delay is not 0f || CrossColor is not 0f;
}

public sealed record AnalogNoise(
    [property: Description("Level of noise added to luma")] float Luma,
    [property: Description("Level of noise added to chroma")] float Chroma,
    [property: Description("Length noise smooths over along each line")] ShortSideLength Length) {
    public static AnalogNoise Default { get; } = new(0f, 0f, ShortSideLength.Of(48d, PixelExtent.Reference));

    public bool Adds => Luma is not 0f || Chroma is not 0f;
}

public sealed record AnalogSnow(
    [property: Description("Brightness of each streak of snow")] float Amount,
    [property: Description("Share of cells along each line that streak")] float Density,
    [property: Description("Length of one streak of snow")] ShortSideLength Length,
    [property: Description("Dimming at the middle of a hum bar")] float Hum,
    [property: Description("Hum bars passing per second")] float HumRate) {
    public static AnalogSnow Default { get; } = new(0f, 0f, ShortSideLength.Of(76.8d, PixelExtent.Reference), 0f, 60f / 1001f);

    public bool Falls => (Amount is not 0f && Density is not 0f) || Hum is not 0f;
}

public sealed record AnalogVideo(
    [property: Description("Luma matrix of the signal, which its filtered planes and snow read")] VideoStandard Matrix,
    ScanLines Lines,
    AnalogSync Sync,
    AnalogLuma Luma,
    AnalogChroma Chroma,
    AnalogNoise Noise,
    AnalogSnow Snow,
    [property: Description("Share of each plane a ghost echo carries")] float Ghost = 0f,
    [property: Description("Ghost delay as a share of the short side")] float GhostDelay = 0f,
    int Seed = 0) : IEffect<AnalogVideo> {

    // --- [STATE]

    public static AnalogVideo Default { get; } =
        new(VideoStandard.Rec601, ScanLines.Create(480), AnalogSync.Default, AnalogLuma.Default, AnalogChroma.Default, AnalogNoise.Default, AnalogSnow.Default);

    public static AnalogVideo ChromaBlur { get; } = Default with {
        Chroma = AnalogChroma.Default with { Bandwidth = ShortSideLength.Of(128d / 3d, PixelExtent.Reference), Vertical = ShortSideLength.Of(12.8d / 3d, PixelExtent.Reference) },
    };

    public TelevisionSystem Television { get; init; } = TelevisionSystem.Ntsc;
    public EffectClock Clock { get; init; } = EffectClock.Default;

    public EffectNeeds Needs => Sync.Moves || Chroma.CrossColor is not 0f || Noise.Adds || Snow.Falls ? Clock.Needs : EffectNeeds.None;

    private bool Filters(PixelExtent extent) => Luma.Filters || Chroma.Filters(extent) || Noise.Adds || Ghost is not 0f;

    // --- [PIPELINE]

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context)
        => (Sync.Moves, Filters(context.Extent), Snow.Falls) is (false, false, false) ? Option<PixelPass>.None
            : Degraded(input, context, (float)Clock.At(context).TotalSeconds).Map(static degraded => Some(degraded));

    private Fin<PixelPass> Degraded(PixelPass input, EffectContext context, float now)
        => from synced in Sync.Moves ? Synced(input, context.Extent, now) : input
           from signaled in Filters(context.Extent) ? Matrix.Decomposed(synced, context, signal => Signal(signal, context.Extent, now)) : synced
           select Snow.Falls ? Snowed(signaled, context.Extent, now) : signaled;

    // --- [SYNC]

    private Fin<PixelPass> Synced(PixelPass input, PixelExtent extent, float now)
        => from taps in Gaussian.Kernel(Sync.Jitter.IsSome ? Sync.JitterPeriod.Pixels(extent) * Lines / extent.Height : 0d, 2d)
           from offsets in PixelExtent.Validated(1, extent.Height)
           let sync = new PixelPass.Generated(offsets, new ProceduralField.VideoSync(
               Lines, Sync.Interlace * extent.ShortSide, (float)Sync.Jitter.Pixels(extent), taps, Sync.Wrinkle * extent.ShortSide, (float)Sync.WrinkleHeight.Pixels(extent),
               Sync.HeadSwitch * extent.ShortSide, (float)Sync.HeadSwitchHeight.Pixels(extent), (float)((1d - Phase((double)Sync.WrinkleRate * now)) * extent.Height),
               (float)Sync.Bounce.Pixels(extent), HashSeed.Of(NoiseStream.VideoSync, Seed, Shot(now))))
           select input.Through(new CoordinateMap.Composed(
               new CoordinateMap.Composed(
                   new CoordinateMap.Planar(
                       Matrix3x2.CreateTranslation(0f, (float)(Phase((double)Sync.RollRate * now) * extent.Height)), Sampling.Linear, (WrapMode.Periodic, WrapMode.Periodic)),
                   new CoordinateMap.Offsets(sync, Matrix4x4.CreateScale(0f, 1f, 0f), Sampling.Linear, (WrapMode.Black, WrapMode.Black))),
               new CoordinateMap.Offsets(sync, Matrix4x4.CreateScale(1f, 0f, 0f), Sampling.Linear, (WrapMode.Clamp, WrapMode.Clamp))));

    // --- [SIGNAL]

    private Fin<PixelPass> Signal(PixelPass signal, PixelExtent extent, float now)
        => from crossed in Chroma.CrossColor is 0f ? signal : Television.CrossColor(signal, extent.Width, Lines, Television.Frame(now), Chroma.CrossColor)
           from noised in Noise.Adds
               ? VideoSignal.LineNoise(crossed, extent, Lines, Noise.Length.Pixels(extent), Noise.Luma, Noise.Chroma, HashSeed.Of(NoiseStream.VideoNoise, Seed, Shot(now)))
               : crossed
           from luma in LumaPlane(noised, extent, Luma.Bandwidth.Pixels(extent))
           from chroma in ChromaPlane(noised, extent)
           select (PixelPass)new PixelPass.Positional(
               luma, new PositionalOperation.Channels(chroma, ChannelSource.InputRed, ChannelSource.SourceGreen, ChannelSource.SourceBlue, ChannelSource.InputAlpha));

    private Fin<PixelPass> LumaPlane(PixelPass signal, PixelExtent extent, double sigma)
        => from band in sigma > 0d ? Rows(signal, Gaussian.Kernel(sigma)) : signal
           from smeared in Luma.Smear.Filter(_ => Luma.SmearMix is not 0f).Map(smear => smear.Pixels(extent)).Map(spread => Rows(band, VideoSignal.Echo(spread, spread, Luma.SmearMix))).IfNone(band)
           from rung in sigma > 0d && Luma.Ringing is not 0f
               ? Rows(Derivative(band, [1f, -2f, 1f]), VideoSignal.Echo(0d, (double)Luma.RingingDelay * extent.ShortSide, 1f)).Map(ring => Added(smeared, ring, (float)(-Luma.Ringing * sigma * sigma)))
               : smeared
           from ghosted in Ghosted(sigma > 0d && Luma.Emboss is not 0f ? Added(rung, Derivative(band, [-1f, 0f, 1f]), (float)(-Luma.Emboss * sigma / 2d)) : rung, extent)
           select ghosted;

    private Fin<PixelPass> ChromaPlane(PixelPass signal, PixelExtent extent)
        => from coarse in Chroma.Pitch.Map(pitch => pitch.Pixels(extent)).Filter(static pitch => pitch > 1d)
               .Map(pitch => new CellGrid(long.Max(1L, long.CreateSaturating(double.Round(extent.Width / pitch, MidpointRounding.ToEven))), extent.Height).Means(signal)
                   .Map(PixelPass (cells) => new PixelPass.Filtered(cells, new ImageFilter.Scale(extent, Sampling.Linear))))
               .IfNone(signal)
           from across in Chroma.Bandwidth.Map(band => Rows(coarse, Gaussian.Kernel(band.Pixels(extent)))).IfNone(coarse)
           from down in Chroma.Vertical
               .Map(band => Gaussian.Kernel(band.Pixels(extent)).Map(PixelPass (taps) => new PixelPass.Filtered(across, new ImageFilter.Separable([1d], taps, WrapMode.Clamp))))
               .IfNone(across)
           from delayed in Chroma.Delay is 0f ? down : Rows(down, VideoSignal.Echo(0d, (double)Chroma.Delay * extent.ShortSide, 1f))
           from ghosted in Ghosted(delayed, extent)
           select ghosted;

    private Fin<PixelPass> Ghosted(PixelPass plane, PixelExtent extent) => Ghost is 0f ? plane : Rows(plane, VideoSignal.Echo(0d, (double)GhostDelay * extent.ShortSide, Ghost));

    private static Fin<PixelPass> Rows(PixelPass plane, Fin<ImmutableArray<double>> taps)
        => taps.Map(PixelPass (kernel) => new PixelPass.Filtered(plane, new ImageFilter.Separable(kernel, [1d], WrapMode.Clamp)));

    private static PixelPass.Filtered Derivative(PixelPass plane, ImmutableArray<float> weights) => new(plane, new ImageFilter.Convolution(weights.Length, 1, weights, WrapMode.Clamp));

    private static PixelPass Added(PixelPass plane, PixelPass other, float weight)
        => BlendingMode.Add.Composite(plane.Opaque, new PixelPass.Point(other.Opaque, new ColorTransform.Affine(Matrix4x4.CreateScale(new Vector3(weight)))), 1f, []).WithAlpha(plane);

    // --- [SNOW]

    private PixelPass.Positional Snowed(PixelPass input, PixelExtent extent, float now)
        => new(input, new PositionalOperation.Snow(
            Lines, Snow.Length.Pixels(extent), Snow.Amount, Snow.Density, Snow.Hum, Phase((double)Snow.HumRate * now), Matrix.Luminance, HashSeed.Of(NoiseStream.VideoSnow, Seed, Shot(now))));

    // --- [TIME]

    private static uint Shot(float now) => BitConverter.SingleToUInt32Bits(now);

    private static double Phase(double turns) => turns - double.Floor(turns);
}
