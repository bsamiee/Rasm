using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Warping;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using UnitsNet;

namespace Rasm.Imaging.Effects.Video;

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

    [Description("Height of the largest shift inside the head switching band, measured from the lower edge")]
    [Range(0f, 1f)]
    public float HeadSwitchPeak { get; init; } = 0.9f;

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

    [Description("Luma bandwidth at −3 dB, used when no blur length is set")]
    public Option<Frequency> Cutoff { get; init; }

    public bool Filters => Cutoff.IsSome || Bandwidth.IsSome || (Smear.IsSome && SmearMix is not 0f);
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

    [Description("Chroma bandwidth at −3 dB, used when no blur length is set")]
    public Option<Frequency> Cutoff { get; init; }

    public bool Filters(PixelExtent extent) => Cutoff.IsSome || Bandwidth.IsSome || Vertical.IsSome || Pitch.Exists(pitch => pitch.Pixels(extent) > 1d) || Delay is not 0f || CrossColor is not 0f;
}

public sealed record AnalogNoise(
    [property: Description("Level of noise added to luma")] float Luma,
    [property: Description("Level of noise added to chroma")] float Chroma,
    [property: Description("Length noise smooths over along each line")] ShortSideLength Length) {
    public static AnalogNoise Default { get; } = new(0f, 0f, ShortSideLength.Create(PixelExtent.Reference.Share(48d)));

    [Description("Share of noise variance common to successive frames")]
    [Range(0f, 1f)]
    public float Link { get; init; } = 0.6f;

    public bool Adds => Luma is not 0f || Chroma is not 0f;
}

public sealed record AnalogSnow(
    [property: Description("Brightness of each streak of snow")] float Amount,
    [property: Description("Share of cells along each line that streak")] Varying<float> Density,
    [property: Description("Length of one streak of snow")] ShortSideLength Length,
    [property: Description("Dimming at the middle of a hum bar")] float Hum,
    [property: Description("Hum bars passing per second")] float HumRate) : IDomains<AnalogSnow> {
    public static Seq<DomainRule<AnalogSnow>> Domains { get; } = [
        DomainRule.Of(static (AnalogSnow state) => state.Amount, static _ => Scale.Free with { Usual = Some((0d, 1d)) }),
        DomainRule.Of(static (AnalogSnow state) => state.Density.Value, static _ => Scale.Percent with { Usual = Some((0d, 0.4d)) }),
    ];

    public static AnalogSnow Default { get; } = new(0f, 0f, ShortSideLength.Create(PixelExtent.Reference.Share(72d)), 0f, 60f / 1001f);

    [Description("Random shift of the start as a share of the streak length")]
    [Range(0f, 1f)]
    public float Start { get; init; } = 1f;

    public bool Falls => (Amount is not 0f && Density.Value is not 0f) || Hum is not 0f;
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
        new(
            VideoStandard.Rec601, ScanLines.Create(480),
            AnalogSync.Default with { HeadSwitch = 0.025f },
            AnalogLuma.Default with { Cutoff = Frequency.FromMegahertz(3d) },
            AnalogChroma.Default with { Cutoff = Frequency.FromMegahertz(0.4d) },
            AnalogNoise.Default with { Luma = 0.03f, Chroma = 0.01f, Length = ShortSideLength.Create(PixelExtent.Reference.Share(3d)) },
            AnalogSnow.Default with { Amount = 0.25f, Density = 0.003f });

    public static AnalogVideo ChromaBlur { get; } = Default with {
        Sync = AnalogSync.Default,
        Luma = AnalogLuma.Default,
        Noise = AnalogNoise.Default,
        Snow = AnalogSnow.Default,
        Chroma = AnalogChroma.Default with {
            Bandwidth = ShortSideLength.Create(PixelExtent.Reference.Share(42d)),
            Vertical = ShortSideLength.Create(PixelExtent.Reference.Share(4d)),
        },
    };

    public TelevisionSystem Television { get; init; } = TelevisionSystem.Ntsc;
    public EffectClock Clock { get; init; } = EffectClock.Default;

    private bool SnowVarying => Snow.Falls && Snow.Amount is not 0f;

    public EffectNeeds Needs => (Sync.Moves || Chroma.CrossColor is not 0f || Noise.Adds || Snow.Falls ? Clock.Needs : EffectNeeds.None)
        + (SnowVarying ? Snow.Density.Needs : EffectNeeds.None);

    // --- [PIPELINE]

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context) {
        PixelExtent extent = context.Extent;
        bool filter = Luma.Filters || Chroma.Filters(extent) || Noise.Adds || Ghost is not 0f;
        return (Sync.Moves, filter, Snow.Falls) switch {
            (false, false, false) => Option<EffectResult>.None,
            _ => from streak in Fault.Unless(!Snow.Falls || (Snow.Length > 0f && Snow.Start is >= 0f and <= 1f), ImagingReason.Range, (Snow.Length, Snow.Start))
                 from tape in Fault.Unless(
                     !Noise.Adds || (Noise.Link is >= 0f and <= 1f && float.IsFinite(Noise.Luma) && float.IsFinite(Noise.Chroma)),
                     ImagingReason.Range, (Noise.Link, Noise.Luma, Noise.Chroma))
                 from sync in Fault.Unless(!Sync.Moves || Sync.HeadSwitchPeak is >= 0f and <= 1f, ImagingReason.Range, Sync.HeadSwitchPeak)
                 from density in SnowVarying ? context.Varied(input, Snow.Density) : new VaryingNumber(0f)
                 let now = Clock.At(context).Held.TotalSeconds
                 from synced in Sync.Moves ? Synced(input, extent, now) : input
                 from signaled in filter ? Matrix.Decomposed(synced, context, signal => Signal(signal, extent, now)) : synced
                 select Some<EffectResult>(Snow.Falls ? new PixelPass.Positional(signaled, new PositionalOperation.Snow(
                     Lines, Snow.Length.Pixels(extent), Snow.Amount, density, Snow.Hum, Phase(Snow.HumRate * now), Matrix.Luminance,
                     HashSeed.Of(NoiseSequence.VideoSnow, Seed, Shot(now)), Snow.Start)) : signaled),
        };
    }

    // --- [SYNC]

    private Fin<PixelPass> Synced(PixelPass input, PixelExtent extent, double now)
        => from taps in Gaussian.Kernel(Sync.Jitter.IsSome ? Sync.JitterPeriod.Pixels(extent) * Lines / extent.Height : 0d, 2d)
           from offsets in PixelExtent.Validated(1, extent.Height)
           let sync = new PixelPass.Generated(offsets, new ProceduralField.VideoSync(
               Lines, Sync.Interlace * extent.ShortSide, (float)Sync.Jitter.Pixels(extent), taps, Sync.Wrinkle * extent.ShortSide, (float)Sync.WrinkleHeight.Pixels(extent),
               Sync.HeadSwitch * extent.ShortSide, (float)Sync.HeadSwitchHeight.Pixels(extent), (float)((1d - Phase(Sync.WrinkleRate * now)) * extent.Height),
               (float)Sync.Bounce.Pixels(extent), HashSeed.Of(NoiseSequence.VideoSync, Seed, Shot(now)), Sync.HeadSwitchPeak))
           select input.Through(new CoordinateMap.Composed(
               new CoordinateMap.Composed(
                   new CoordinateMap.Planar(
                       Matrix3x2.CreateTranslation(0f, (float)(Phase(Sync.RollRate * now) * extent.Height)), Sampling.Linear, (WrapMode.Periodic, WrapMode.Periodic)),
                   new CoordinateMap.Offsets(sync, Matrix4x4.CreateScale(0f, 1f, 0f), Sampling.Linear, (WrapMode.Black, WrapMode.Black))),
               new CoordinateMap.Offsets(sync, Matrix4x4.CreateScale(1f, 0f, 0f), Sampling.Linear, (WrapMode.Clamp, WrapMode.Clamp))));

    // --- [SIGNAL]

    private Fin<PixelPass> Signal(PixelPass signal, PixelExtent extent, double now)
        => from crossed in Chroma.CrossColor is 0f ? signal : Television.CrossColor(signal, extent.Width, Lines, Television.Frame(now), Chroma.CrossColor)
           let noised = Noise.Adds
               ? new PixelPass.Positional(crossed, new PositionalOperation.VideoNoise(
                   (float)Noise.Length.Pixels(extent), Lines, Noise.Luma, Noise.Chroma, Noise.Link, HashSeed.Of(NoiseSequence.VideoNoise, Seed, Shot(now))))
               : crossed
           from lumaWidth in VideoSignal.Bandwidth(Luma.Bandwidth, Luma.Cutoff, extent)
           from luma in LumaPlane(noised, extent, lumaWidth)
           from chroma in ChromaPlane(noised, extent)
           select (PixelPass)new PixelPass.Positional(
               luma, new PositionalOperation.Channels(chroma, ChannelSource.InputRed, ChannelSource.SourceGreen, ChannelSource.SourceBlue, ChannelSource.InputAlpha));

    private Fin<PixelPass> LumaPlane(PixelPass signal, PixelExtent extent, double sigma)
        => from band in Gaussian.Blurred(signal, sigma, 0d, WrapMode.Clamp)
           from smeared in Luma.Smear.Filter(_ => Luma.SmearMix is not 0f).Map(smear => smear.Pixels(extent))
               .Map(spread => Rows(band, VideoSignal.Echo(spread, spread, Luma.SmearMix))).IfNone(band)
           from rung in sigma > 0d && Luma.Ringing is not 0f
               ? Rows(Derivative(band, [1f, -2f, 1f]), VideoSignal.Echo(0d, (double)Luma.RingingDelay * extent.ShortSide, 1f))
                   .Map(ring => Added(smeared, ring, (float)(-Luma.Ringing * sigma * sigma)))
               : smeared
           from ghosted in Ghosted(sigma > 0d && Luma.Emboss is not 0f ? Added(rung, Derivative(band, [-1f, 0f, 1f]), (float)(-Luma.Emboss * sigma / 2d)) : rung, extent)
           select ghosted;

    private Fin<PixelPass> ChromaPlane(PixelPass signal, PixelExtent extent)
        => from coarse in Chroma.Pitch.Map(pitch => pitch.Pixels(extent)).Filter(static pitch => pitch > 1d)
               .Map(pitch => ProceduralField.CellMeans.Fit(signal, extent, pitch, 1d)
                   .Map(PixelPass (cells) => new PixelPass.Filtered(cells, new ImageFilter.Scale(extent, Sampling.Linear))))
               .IfNone(signal)
           from sigma in VideoSignal.Bandwidth(Chroma.Bandwidth, Chroma.Cutoff, extent)
           from across in Gaussian.Blurred(coarse, sigma, 0d, WrapMode.Clamp)
           from down in Gaussian.Blurred(across, 0d, Chroma.Vertical.Pixels(extent), WrapMode.Clamp)
           from delayed in Chroma.Delay is 0f ? down : Rows(down, VideoSignal.Echo(0d, (double)Chroma.Delay * extent.ShortSide, 1f))
           from ghosted in Ghosted(delayed, extent)
           select ghosted;

    private Fin<PixelPass> Ghosted(PixelPass plane, PixelExtent extent) => Ghost is 0f ? plane : Rows(plane, VideoSignal.Echo(0d, (double)GhostDelay * extent.ShortSide, Ghost));

    private static Fin<PixelPass> Rows(PixelPass plane, Fin<ImmutableArray<double>> taps)
        => taps.Map(PixelPass (kernel) => new PixelPass.Filtered(plane, new ImageFilter.Separable(kernel, [1d], WrapMode.Clamp)));

    private static PixelPass.Filtered Derivative(PixelPass plane, ImmutableArray<float> weights) => new(plane, new ImageFilter.Correlation(weights.Length, 1, weights, WrapMode.Clamp));

    private static PixelPass Added(PixelPass plane, PixelPass other, float weight)
        => BlendingMode.Add.Composite(plane.Opaque, new PixelPass.Point(other.Opaque, new ColorTransform.Affine(Matrix4x4.CreateScale(new Vector3(weight)))),
            1f, []).WithAlpha(plane);

    // --- [TIME]

    private uint Shot(double now) => unchecked((uint)Television.Frame(now));

    private static double Phase(double turns) => turns - double.Floor(turns);
}
