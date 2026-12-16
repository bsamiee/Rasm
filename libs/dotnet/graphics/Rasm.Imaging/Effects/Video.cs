using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Quantization;
using Rasm.Imaging.Warping;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Editing.Values;
using UnitsNet;
using Wacton.Unicolour;

namespace Rasm.Imaging.Effects;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum<string>]
public sealed partial class VideoStandard {
    public static readonly VideoStandard Rec601 = new("rec601", YbrConfiguration.Rec601);
    public static readonly VideoStandard Rec709 = new("rec709", YbrConfiguration.Rec709);

    public YbrConfiguration Ybr { get; }

    public Vector3 Luminance => new((float)Ybr.Kr, (float)Ybr.Kg, (float)Ybr.Kb);

    public static Transfer Encoding(EffectContext context) => context.Formed ? new Transfer.Linear() : context.Display.Encoding.Transfer;

    public Fin<PixelPass> Decomposed(PixelPass input, EffectContext context, Func<PixelPass, Fin<PixelPass>> planes)
        => VideoSignal.Decomposed(input, Ybr, Encoding(context), planes);
}

[ValueObject<int>(
    ConversionToKeyMemberType = ConversionOperatorsGeneration.None, UnsafeConversionToKeyMemberType = ConversionOperatorsGeneration.Implicit, SkipIParsable = true,
    AdditionOperators = OperatorsGeneration.None, SubtractionOperators = OperatorsGeneration.None, MultiplyOperators = OperatorsGeneration.None, DivisionOperators = OperatorsGeneration.None)]
[ValidationError<Fault<ImagingReason>>]
public sealed partial class ScanLines {
    static partial void ValidateFactoryArguments(ref Fault<ImagingReason>? validationError, ref int value)
        => validationError = value >= 1 ? null : Fault.Of(ImagingReason.Range, value);
}

public sealed record PixelSort(
    [property: Description("Measure that bounds each run and orders its pixels")] SortMetric Key,
    [property: Description("Lowest metric a sorted run holds")] float Low,
    [property: Description("Highest metric a sorted run holds")] float High,
    SortDirection Direction) : IEffect<PixelSort>, IDomains<PixelSort> {
    public static Seq<DomainRule<PixelSort>> Domains { get; } = [
        DomainRule.Of(static (PixelSort state) => state.High, static _ => Scale.Free with { Usual = Some((0d, 1d)) }),
    ];

    public static PixelSort Default { get; } = new(SortMetric.Luma, 0f, 0.3f, SortDirection.Right);

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => Some<EffectResult>(Direction.Sorted(input, Key, context.Formed ? GradingStyle.Video : GradingStyle.Linear, context.Working, Low, High));
}

public sealed record CodecDamage(
    [property: Range(1, 100)] int Quality,
    [property: Description("Color layout the codec stores, chroma subsampling among them")] JpegColor ColorType,
    [property: Description("Times the picture passes through the codec, 0 resizing it to its coded size alone")] int Generations = 1) : IEffect<CodecDamage>, IDomains<CodecDamage> {
    public static Seq<DomainRule<CodecDamage>> Domains { get; } = [
        DomainRule.Of(static (CodecDamage state) => state.Quality, static _ => Scale.Count.Within(1d, 100d) with { Usual = Some((5d, 95d)) }),
    ];

    public static CodecDamage Default { get; } = new(75, JpegColor.Ratio420);

    public static CodecDamage Jpeg { get; } = Default with { Quality = 60, Coded = ScanLines.Create(360) };

    [Description("Line count the picture is coded at, its width kept to aspect")]
    public Option<ScanLines> Coded { get; init; }

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => (Coded.Traverse(lines => PixelExtent.Validated(
                    int.CreateSaturating(double.Max(1d, double.Round(context.Extent.Width * (double)lines / context.Extent.Height, MidpointRounding.ToEven))), lines)).As(),
                RasterCodec.Jpeg.Validated(Quality, ColorType))
            .Apply((size, codec) => Some<EffectResult>(new PixelPass.Quantized(input, new QuantizationScheme.Jpeg(codec, Generations, size, VideoStandard.Encoding(context)))))
            .As();
}

public sealed record Glitch(
    ShortSideLength BlockWidth,
    ShortSideLength BlockHeight,
    [property: Description("Share of blocks each held frame moves and corrupts")] Varying<float> BlockDensity,
    [property: Description("Height of one sawtooth of tearing")] ShortSideLength TearPeriod,
    Angle SplitDirection,
    [property: Description("Share by which split reach varies from one held frame to the next")] float SplitJitter,
    [property: Description("Share of split reach the red and blue channels smear across")] float Slide,
    [property: Description("Luma matrix separating the planes that corruption bends")] VideoStandard Matrix,
    [property: Description("Bend of luma inside a corrupted block")] float LumaCorruption,
    [property: Description("Bend of chroma inside a corrupted block")] float ChromaCorruption,
    [property: Description("Edge rule where moved blocks and split channels read past the picture")] WrapMode Wrap,
    int Seed) : IEffect<Glitch>, IDomains<Glitch> {
    public static Seq<DomainRule<Glitch>> Domains { get; } = [
        DomainRule.Of(static (Glitch state) => state.BlockDensity.Value, static _ => Scale.Percent with { Usual = Some((0d, 0.6d)) }),
    ];

    // --- [STATE]

    public static Glitch Default { get; } = new(
        ShortSideLength.Create(2f), ShortSideLength.Create(0.2f), 0f, ShortSideLength.Create(float.Tau / 20f), Angle.Zero, 0f, 0f, VideoStandard.Rec601, 0f, 0f, WrapMode.Periodic, 0);

    public static Glitch Corruption { get; } = Default with {
        BlockWidth = ShortSideLength.Create(PixelExtent.Reference.Share(57.6d)),
        BlockHeight = ShortSideLength.Create(PixelExtent.Reference.Share(57.6d)),
        BlockDensity = 0.2f,
        BlockShift = ShortSideLength.Create(PixelExtent.Reference.Share(7.68d)),
        ChromaCorruption = 0.6f,
        Hold = Hold.Create(NodaTime.Duration.FromSeconds(0.5d)),
    };

    public static Glitch BlockGlitch { get; } = Default with {
        BlockDensity = 0.2f,
        BlockShift = ShortSideLength.Create(PixelExtent.Reference.Share(96d)),
        Split = ShortSideLength.Create(PixelExtent.Reference.Share(57.6d)),
        Hold = Hold.Create(NodaTime.Duration.FromSeconds(1d / 12d)),
    };

    [Description("Farthest a moved block travels across")]
    public Option<ShortSideLength> BlockShift { get; init; }

    [Description("Farthest a moved block travels up or down")]
    public Option<ShortSideLength> BlockLift { get; init; }

    [Description("Sideways sweep of each sawtooth of tearing")]
    public Option<ShortSideLength> Tear { get; init; }

    [Description("Reach of the red and blue channels away from green")]
    public Option<ShortSideLength> Split { get; init; }

    public EffectClock Clock { get; init; } = EffectClock.Default;
    public Hold Hold { get; init; } = Hold.MinValue;

    private bool Moves => (BlockDensity.Value is not 0f && (BlockShift.IsSome || BlockLift.IsSome)) || Tear.IsSome;
    private bool Corrupts => BlockDensity.Value is not 0f && (LumaCorruption is not 0f || ChromaCorruption is not 0f);

    public EffectNeeds Needs => Moves || Corrupts || (Split.IsSome && SplitJitter is not 0f) ? Clock.Needs : EffectNeeds.None;

    // --- [PIPELINE]

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => !Moves && !Corrupts && Split.IsNone ? Option<EffectResult>.None
            : from sized in Fault.Unless(BlockWidth > 0f && BlockHeight > 0f && (!(Moves || Split.IsSome) || TearPeriod > 0f),
                  ImagingReason.Range, (BlockWidth, BlockHeight, TearPeriod))
              from density in context.Varied(input, BlockDensity)
              let extent = context.Extent
              let block = new Vector2((float)BlockWidth.Pixels(extent), (float)BlockHeight.Pixels(extent))
              let seed = HashSeed.Of(NoiseSequence.Glitch, Seed, Hold.Period(Clock.At(context)))
              let movement = Moves || Split.IsSome ? Some(Displaced(context, block, density, seed)) : Option<Seq<WarpSample>>.None
              from result in Corrupts
                  ? Matrix.Decomposed(movement.Map(PixelPass (samples) => new PixelPass.Warped(input, samples)).IfNone(input), context, signal =>
                        new PixelPass.Generated(extent, new ProceduralField.GlitchCorruption(signal, block, density, LumaCorruption, ChromaCorruption, seed)))
                      .Map(static pass => Some<EffectResult>(pass))
                  : movement.Map(EffectResult (samples) => new EffectResult.Movement(samples))
              select result;

    private Seq<WarpSample> Displaced(EffectContext context, Vector2 block, VaryingNumber density, HashSeed seed) {
        PixelExtent extent = context.Extent;
        PixelPass plane = new PixelPass.Generated(extent, new ProceduralField.GlitchOffsets(
            block, new Vector2((float)BlockShift.Pixels(extent), (float)BlockLift.Pixels(extent)), SplitJitter, density,
            (float)Tear.Pixels(extent), (float)TearPeriod.Pixels(extent), seed));
        CoordinateMap moved = new CoordinateMap.Offsets(plane, Matrix4x4.CreateScale(1f, 1f, 0f), Sampling.Nearest, (Wrap, Wrap));
        return Split.Map(split => {
            Vector2 reach = Vector2.TransformNormal(new Vector2(-(float)split.Pixels(extent), 0f), Matrix3x2.CreateRotation(-(float)SplitDirection.Radians));
            return (CoordinateMap.Integrated(context.Integration, tau => Sample(reach * (float)(1d - Slide + Slide * tau), Vector4.UnitX))
                + CoordinateMap.Integrated(context.Integration, tau => Sample(reach * (float)(Slide * (1d - tau) - 1d), Vector4.UnitZ)))
                .Add(Sample(Vector2.Zero, new Vector4(0f, 1f, 0f, 1f)));
        }).IfNone(() => Seq(new WarpSample(moved, Vector4.One)));

        WarpSample Sample(Vector2 shift, Vector4 gains) {
            CoordinateMap split = new CoordinateMap.Offsets(
                plane, Matrix4x4.Create(Vector4.Zero, Vector4.Zero, new Vector4(shift, 0f, 0f), Vector4.UnitW), Sampling.Linear, (Wrap, Wrap));
            return new WarpSample(Moves ? new CoordinateMap.Composed(moved, split) : split, gains);
        }
    }
}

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

    public bool Filters(PixelExtent extent) => Bandwidth.IsSome || Vertical.IsSome || Pitch.Exists(pitch => pitch.Pixels(extent) > 1d) || Delay is not 0f || CrossColor is not 0f;
}

public sealed record AnalogNoise(
    [property: Description("Level of noise added to luma")] float Luma,
    [property: Description("Level of noise added to chroma")] float Chroma,
    [property: Description("Length noise smooths over along each line")] ShortSideLength Length) {
    public static AnalogNoise Default { get; } = new(0f, 0f, ShortSideLength.Create(PixelExtent.Reference.Share(48d)));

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

    public static AnalogSnow Default { get; } = new(0f, 0f, ShortSideLength.Create(PixelExtent.Reference.Share(76.8d)), 0f, 60f / 1001f);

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
        new(VideoStandard.Rec601, ScanLines.Create(480), AnalogSync.Default, AnalogLuma.Default, AnalogChroma.Default, AnalogNoise.Default, AnalogSnow.Default);

    public static AnalogVideo ChromaBlur { get; } = Default with {
        Chroma = AnalogChroma.Default with { Bandwidth = ShortSideLength.Create(PixelExtent.Reference.Share(128d / 3d)), Vertical = ShortSideLength.Create(PixelExtent.Reference.Share(12.8d / 3d)) },
    };

    public TelevisionSystem Television { get; init; } = TelevisionSystem.Ntsc;
    public EffectClock Clock { get; init; } = EffectClock.Default;

    public EffectNeeds Needs => Sync.Moves || Chroma.CrossColor is not 0f || Noise.Adds || Snow.Falls ? Clock.Needs : EffectNeeds.None;

    // --- [PIPELINE]

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context) {
        PixelExtent extent = context.Extent;
        bool filter = Luma.Filters || Chroma.Filters(extent) || Noise.Adds || Ghost is not 0f;
        return (Sync.Moves, filter, Snow.Falls) switch {
            (false, false, false) => Option<EffectResult>.None,
            _ => from streak in Fault.Unless(!Snow.Falls || Snow.Length > 0f, ImagingReason.Range, Snow.Length)
                 from density in Snow.Falls && Snow.Amount is not 0f ? context.Varied(input, Snow.Density) : new VaryingNumber(0f)
                 let now = (float)Clock.At(context).TotalSeconds
                 from synced in Sync.Moves ? Synced(input, extent, now) : input
                 from signaled in filter ? Matrix.Decomposed(synced, context, signal => Signal(signal, extent, now)) : synced
                 select Some<EffectResult>(Snow.Falls ? new PixelPass.Positional(signaled, new PositionalOperation.Snow(
                     Lines, Snow.Length.Pixels(extent), Snow.Amount, density, Snow.Hum, Phase((double)Snow.HumRate * now), Matrix.Luminance,
                     HashSeed.Of(NoiseSequence.VideoSnow, Seed, Shot(now)))) : signaled),
        };
    }

    // --- [SYNC]

    private Fin<PixelPass> Synced(PixelPass input, PixelExtent extent, float now)
        => from taps in Gaussian.Kernel(Sync.Jitter.IsSome ? Sync.JitterPeriod.Pixels(extent) * Lines / extent.Height : 0d, 2d)
           from offsets in PixelExtent.Validated(1, extent.Height)
           let sync = new PixelPass.Generated(offsets, new ProceduralField.VideoSync(
               Lines, Sync.Interlace * extent.ShortSide, (float)Sync.Jitter.Pixels(extent), taps, Sync.Wrinkle * extent.ShortSide, (float)Sync.WrinkleHeight.Pixels(extent),
               Sync.HeadSwitch * extent.ShortSide, (float)Sync.HeadSwitchHeight.Pixels(extent), (float)((1d - Phase((double)Sync.WrinkleRate * now)) * extent.Height),
               (float)Sync.Bounce.Pixels(extent), HashSeed.Of(NoiseSequence.VideoSync, Seed, Shot(now))))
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
               ? VideoSignal.LineNoise(crossed, extent, Lines, Noise.Length.Pixels(extent), Noise.Luma, Noise.Chroma, HashSeed.Of(NoiseSequence.VideoNoise, Seed, Shot(now)))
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
               .Map(pitch => CellGrid.Fit(extent, pitch, 1d).Means(signal)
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

    private static PixelPass.Filtered Derivative(PixelPass plane, ImmutableArray<float> weights)
        => new(plane, new ImageFilter.Convolution(weights.Length, 1, weights, WrapMode.Clamp));

    private static PixelPass Added(PixelPass plane, PixelPass other, float weight)
        => BlendingMode.Add.Composite(plane.Opaque, new PixelPass.Point(other.Opaque, new ColorTransform.Affine(Matrix4x4.CreateScale(new Vector3(weight)))), 1f, []).WithAlpha(plane);

    // --- [TIME]

    private static uint Shot(float now) => BitConverter.SingleToUInt32Bits(now);

    private static double Phase(double turns) => turns - double.Floor(turns);
}

public sealed record CrtDisplay(
    PhosphorMask Mask,
    [property: Description("Width of one phosphor triad")] ShortSideLength Pitch,
    [property: Description("0 hides the phosphor mask, 1 shows it whole")] float MaskStrength,
    ScanLines Lines,
    bool Interlaced,
    [property: Description("Darkening between scan lines, 0 none, 1 full")] float ScanlineDepth,
    [property: Description("0 fills the screen, 0.5 collapses the picture to a line, 1 to a point")] float Collapse,
    [property: Description("Barrel distortion of curved glass")] float Curvature,
    [property: Description("0 crops the curved picture to fill the screen, 1 keeps the whole picture inside the glass")] float Framing) : IEffect<CrtDisplay>, IDomains<CrtDisplay> {
    public static Seq<DomainRule<CrtDisplay>> Domains { get; } = [
        DomainRule.Of(static (CrtDisplay state) => state.ScanlineDepth, static _ => Scale.Percent with { Usual = Some((0d, 1d)) }),
    ];

    // --- [STATE]

    public static CrtDisplay Default { get; } =
        new(PhosphorMask.SlotMask, ShortSideLength.Create(PixelExtent.Reference.Share(8d)), 0.8f, ScanLines.Create(480), Interlaced: false, 1f, 0f, 0f, 0f);

    public static CrtDisplay CathodeRayTube { get; } = Default with {
        Mask = PhosphorMask.ApertureGrille,
        Pitch = ShortSideLength.Create(PixelExtent.Reference.Share(3d)),
        MaskStrength = 0.705394f,
        Lines = ScanLines.Create(240),
        ScanlineDepth = 0.5f,
        Glow = ShortSideLength.Create(PixelExtent.Reference.Share(6.4d)),
        Curvature = 0.0497677f,
    };

    public static CrtDisplay Scanlines { get; } = Default with { MaskStrength = 0f, ScanlineDepth = 0.4f };

    [Description("Spread of glow around lit phosphors")]
    public Option<ShortSideLength> Glow { get; init; }

    [Description("Weight of the near lobe of glow, its far lobe taking the rest")]
    public float GlowShare { get; init; } = 0.890909f;

    public TelevisionSystem Television { get; init; } = TelevisionSystem.Ntsc;
    public EffectClock Clock { get; init; } = EffectClock.Default;

    private bool Lit => MaskStrength is not 0f || ScanlineDepth is not 0f || Collapse is not 0f;

    private Vector2 Scales => new(float.Clamp(2f - 2f * Collapse, 1f / Lines, 1f), float.Max(1f - 2f * Collapse, 1f / Lines));

    public EffectNeeds Needs => ScanlineDepth is not 0f && Interlaced ? Clock.Needs : EffectNeeds.None;

    // --- [PIPELINE]

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => !Lit && Glow.IsNone && Curvature is 0f ? Option<EffectResult>.None
            : from sized in Fault.Unless(!Lit || Pitch > 0f, ImagingReason.Range, Pitch)
              from glowed in Glowed(
                  Collapse is 0f
                      ? input
                      : input.Through(new CoordinateMap.Planar(
                          Matrix3x2.CreateScale(Vector2.One / Scales, context.Extent.Point(UnitPoint.Center.Vector)), Sampling.Linear, (WrapMode.Black, WrapMode.Black))),
                  context.Extent)
              let rastered = Lit ? Rastered(glowed, context) : glowed
              from glassed in Curvature is 0f ? rastered : Glass(context.Extent).Map(glass => rastered.Through(glass))
              select Some<EffectResult>(glassed);

    private Fin<PixelPass> Glowed(PixelPass collapsed, PixelExtent extent)
        => Glow.Map(glow => (float)glow.Pixels(extent))
            .Map(sigma => VideoSignal.Halation(collapsed, [(new Vector2(sigma), GlowShare), (new Vector2(float.Sqrt(17f), float.Sqrt(2f)) * sigma, 1f - GlowShare)]))
            .IfNone(collapsed);

    private PixelPass.Positional Rastered(PixelPass input, EffectContext context)
        => new(input, new PositionalOperation.Raster(
            Lines, Interlaced, Interlaced ? Television.Frame((float)Clock.At(context).TotalSeconds) : 0L, Scales, Mask, Pitch.Pixels(context.Extent), MaskStrength, ScanlineDepth));

    private Fin<CoordinateMap> Glass(PixelExtent extent)
        => from window in ViewWindow.Centered(2f * extent.Width / int.Max(extent.Width, extent.Height), extent)
           from lens in LensDistortion.Validated(-Curvature, 0d, 0d, 0d, 0d)
           select new LensProfile(Dispersion: 0d, Fit: Framing) { Lens = lens, Resampling = Resampling.Default }.Map(new Projection.Rectilinear(extent, window));
}
