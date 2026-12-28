using System.ComponentModel;
using System.Drawing;
using System.Numerics;
using MathNet.Numerics.Integration;
using Rasm.Editing.Values;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Quantization;
using Rasm.Imaging.Tone;
using Rasm.Imaging.Warping;
using Wacton.Unicolour;

namespace Rasm.Imaging.Effects;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record EffectContext(PixelExtent Extent, Gamut Working, DisplayDevice Display) {
    private static readonly Func<int, GaussLegendreRule> s_rules = memoUnsafe(static (int count) => new GaussLegendreRule(0d, 1d, count));

    public Transfer Signal { get; init; } = new Transfer.Linear();
    public Option<(PixelExtent Extent, Point Origin)> Window { get; init; }
    public Option<OutputDepth> Depth { get; init; }
    public double Exposure { get; init; }

    [Description("Width of the whole picture on paper")]
    public Option<UnitsNet.Length> PrintWidth { get; init; }

    public Option<Camera> Camera { get; init; }
    public Option<Camera> PreviousCamera { get; init; }
    public Option<SceneLights> Lights { get; init; }
    public HashMap<Guid, ushort> Owners { get; init; }
    public Option<PixelPass> Subject { get; init; }
    public Option<NodaTime.Duration> Time { get; init; }
    public HashMap<GuideRole, PixelPass> Guides { get; init; }
    public Option<(PixelPass Pass, ColorEncoding Encoding)> SourceColor { get; init; }
    public HashMap<string, PixelFrame> Images { get; init; }
    public HashMap<string, ColorTransform> Luts { get; init; }
    public int Samples { get; init; } = 32;
    public bool Rendering { get; init; }

    public bool DisplayReferred { get; init; }
    public bool Formed => DisplayReferred;
    public ColorEncoding Encoding => new(Working, Signal);
    public float ReferenceWhite { get; init; } = 1f;
    public BlendingSpace Blending
        => (DisplayReferred, Signal is Transfer.Linear) switch {
            (false, true) => new BlendingSpace.SceneLinear(Working) { White = ReferenceWhite },
            (true, true) => new BlendingSpace.Display(Working) { White = ReferenceWhite },
            (_, false) => new BlendingSpace.Signal(Working),
        };
    public GaussLegendreRule Integration => s_rules(Samples);

    // --- [READS]

    public Option<PixelPass> Guide(GuideRole role) => Guides.Find(role);

    internal Fin<PixelPass> Required(GuideRole role) => Guide(role).ToFin(Fault.Of(ImagingReason.Missing, role));

    internal Fin<Camera> View => Camera.ToFin(Fault.Of(ImagingReason.Missing, nameof(Camera)));

    internal Fin<(Camera Camera, PixelPass Positions)> Surface
        => (View, Required(GuideRole.Depth)).Apply(static (Camera Camera, PixelPass Positions) (camera, depth) =>
            (camera, new PixelPass.Positional(depth, new PositionalOperation.WorldPosition(camera, Matrix4x4.Identity)))).As();

    public Fin<PixelFrame> Image(string path) => Images.Find(path).ToFin(Fault.Of(ImagingReason.Missing, path));

    public Fin<ColorTransform> Lut(string path) => Luts.Find(path).ToFin(Fault.Of(ImagingReason.Missing, path));

    public Fin<Vector4> Light(Guid light) => Lights.Bind(held => held.Lights.Find(light)).ToFin(Fault.Of(ImagingReason.Missing, light));

    // --- [VARIATION]

    public Fin<VaryingNumber> Varied(PixelPass input, Varying<float> number)
        => number.Follows.Traverse(coverage => coverage.Plane(input, this)).As().Map(plane => new VaryingNumber(number.Value, number.Least, plane.Flatten()));

    internal Fin<VaryingNumber> Varied(PixelPass input, Varying<ShortSideLength> length) => Varied(input, length.Map(size => (float)size.Pixels(Extent)));

    public Fin<PointScatter> Scattered<TEffect>(PixelPass input, Scatter scatter, NodaTime.Duration time, float reach = 1f, uint period = 0u)
        => from valid in Fault.Unless(scatter.IsValid && reach is >= 0f and < float.PositiveInfinity, ImagingReason.Range, (scatter, reach))
           from places in scatter.Fitted(Extent)
           from size in Varied(input, places.Size.Map(static side => (float)side))
           from density in Varied(input, places.Density)
           from gain in Varied(input, places.Brightness.Map(float.Exp2))
           from attractor in places.Attraction is 0f ? new VaryingNumber(0f) : Varied(input, new Varying<float>(1f) { Follows = places.Attractor })
           from stream in places.Alignment > 0f ? places.Stream.Traverse(Required).As() : Option<PixelPass>.None
           from sites in places.Relaxation.Traverse(rounds => PixelExtent.Validated(rounds.Tile, rounds.Tile)
               .Map(PixelPass (tile) => new PixelPass.Generated(tile, new ProceduralField.ScatterSites((uint)places.Seed, rounds)))).As()
           let placed = new PointScatter(places, density, size, gain, time.TotalSeconds, HashSeed.Of<TEffect>(places.Seed, period)) {
               Attractor = attractor, Stream = stream, Sites = sites,
               Travel = places.Anchor.Map(at => DistanceField.Point(Extent, at) - new Vector2(places.Spacing / 2f)).IfNone(Vector2.Zero),
           }
           from fit in Fault.Unless(placed.Fits(radius => radius * reach), ImagingReason.Range, (scatter.Size.Value, scatter.Spacing, scatter.Levels, reach))
           select placed;

    public Fin<PointPopulation> Populated<TEffect>(PixelPass input, Scatter scatter, Option<Clustering> clustering, NodaTime.Duration time, float reach = 1f)
        => from elements in Scattered<TEffect>(input, scatter, time, reach)
           from clusters in clustering.Traverse(given =>
               from valid in Fault.Unless(given.Members is >= 1f and < float.PositiveInfinity && given.Shape.KnotCount is >= 0 and <= 16, ImagingReason.Range, given)
               from places in Scattered<Clustering>(input, given.Places, time)
               select new PointClusters(places with { Gain = places.Gain with { Value = places.Gain.Value * given.Members } }, given.Shape)).As()
           select new PointPopulation(elements, clusters);

    // --- [LAYERS]

    internal PixelPass Field(ProceduralField field) => new PixelPass.Generated(Extent, field);

    internal EffectResult Picture(ProceduralField field) => Field(field);

    internal EffectResult Light(ProceduralField field) => new EffectResult.Light(Field(field));

    internal EffectResult Layer(ProceduralField field, Func<PixelPass, PixelPass>? finish = null)
        => new EffectResult.Layer(finish is null ? Field(field) : finish(Field(field)));

    public PixelPass Diffused(PixelPass layer, PixelPass input, Option<ShortSideLength> radius)
        => radius.Fold(layer, (held, reach) => held.Times(new PixelPass.Filtered(input.Straight, new ImageFilter.Gaussian(reach.Pixels(Extent) / 3d, WrapMode.Clamp))));

    internal Fin<Option<EffectResult>> Spread(
        PixelPass input, Coverage source, float strength, float threshold, float knee, Func<PixelPass, PixelExtent, Fin<PixelPass>> scatter, double radius = 0d) {
        int step = source.Layers.IsEmpty ? 1 : int.Clamp(int.CreateSaturating(radius / 2d), 1, int.Max(1, Extent.ShortSide / 2));
        return strength switch {
            0f => Option<EffectResult>.None,
            _ when strength is not (>= 0f and <= 1f) || threshold is not (>= 0f and < float.PositiveInfinity) || knee is not (>= 0f and < float.PositiveInfinity)
                => Fault.Of(ImagingReason.Range, (strength, threshold, knee)),
            _ => from size in PixelExtent.Validated(Extent.Width / step, Extent.Height / step)
                 from masks in source.Masks(input, this)
                 let bright = Glare.Bright(input, threshold, knee, masks)
                 let sampled = size == Extent ? bright : new PixelPass.Filtered(bright, new ImageFilter.Scale(size, Sampling.Lanczos))
                 from light in scatter(sampled, size)
                 let spread = size == Extent && masks.IsEmpty && threshold is 0f && knee is 0f
                     ? light.WithAlpha(input)
                     : new PixelPass.Filtered(input, new ImageFilter.Residual(bright, light))
                 select BlendingMode.Normal.Mixed(input, spread, strength, []).Map(static EffectResult (mixed) => mixed),
        };
    }

    // --- [COLORS]

    public EffectContext Shown(DisplayDevice display)
        => this with { Display = display, Working = display.Encoding.Gamut, Signal = display.Encoding.Transfer, DisplayReferred = true };

    public SignalLight Encoded(Unicolour color) => new(Working.Linear(color), Signal.Encode);

    internal PixelPass Decoded(PixelPass pass) => Signal is Transfer.Linear ? pass : new PixelPass.Point(pass, Signal.Decode);

    internal PixelPass Encoded(PixelPass pass) => Signal is Transfer.Linear ? pass : new PixelPass.Point(pass, Signal.Encode);

    public Fin<RampTable> Ramp(ColorRamp ramp) => RampTable.Of(ramp, Working, RampSampling.Endpoint);

    public Fin<PixelPass> Table(Seq<Unicolour> colors) => PixelPass.Table([.. colors.Map(Working.Linear)]).Map(straight => new PixelPass.Point(straight.Opaque, Signal.Encode).WithAlpha(straight));

    public Fin<PixelPass> Associated(ImmutableArray<Vector4> lights)
        => PixelFrame.Row(lights.AsSpan(), new PixelContent.Colors(AlphaConvention.Straight, new ColorEncoding(Working, new Transfer.Linear())))
            .Map(PixelPass (row) => new PixelPass.Point(PixelPass.Of(row), Signal.Encode));
}

public sealed record SceneLights(Option<Vector4> Sun, HashMap<Guid, Vector4> Lights);

public sealed record EffectClock(NodaTime.Duration Clock, float Pace) {
    public static EffectClock Default { get; } = new(NodaTime.Duration.Zero, Pace: 1f);

    private static readonly Int128 s_wrap = NodaTime.Duration.FromSeconds(1 << 14).ToInt128Nanoseconds();

    [Description("Time held at each sample. Omit to run continuously with one seed")]
    public Option<Hold> Hold { get; init; }

    public EffectNeeds Needs => new() { Time = Pace is not 0f };

    internal EffectNeeds Reseeding => Hold.IsSome ? Needs : EffectNeeds.None;

    public (NodaTime.Duration Time, NodaTime.Duration Held, uint Period) At(EffectContext context) {
        NodaTime.Duration time = NodaTime.Duration.FromNanoseconds((Clock + context.Time.Map(time => time * Pace).IfNone(NodaTime.Duration.Zero)).ToInt128Nanoseconds() % s_wrap);
        (NodaTime.Duration held, uint period) = Hold.Map(hold => hold.At(time)).IfNone((time, 0u));
        return (time, held, period);
    }
}

[ValueObject<NodaTime.Duration>(SkipIParsable = true, AdditionOperators = OperatorsGeneration.None, SubtractionOperators = OperatorsGeneration.None,
    MultiplyOperators = OperatorsGeneration.None, DivisionOperators = OperatorsGeneration.None)]
[ValidationError<Fault<ImagingReason>>]
public sealed partial class Hold {
    private static readonly NodaTime.Duration s_shortest = NodaTime.Duration.FromMilliseconds(1);
    private static readonly NodaTime.Duration s_longest = NodaTime.Duration.FromSeconds(8);

    public static Hold MinValue { get; } = new(s_shortest);

    public (NodaTime.Duration Held, uint Period) At(NodaTime.Duration time) {
        Int128 interval = _value.ToInt128Nanoseconds();
        (Int128 quotient, Int128 remainder) = Int128.DivRem(time.ToInt128Nanoseconds(), interval);
        Int128 period = remainder < 0 ? quotient - 1 : quotient;
        return (NodaTime.Duration.FromNanoseconds(interval * period), uint.CreateTruncating(period));
    }

    static partial void ValidateFactoryArguments(ref Fault<ImagingReason>? validationError, ref NodaTime.Duration value)
        => validationError = value >= s_shortest && value <= s_longest ? null : Fault.Of(ImagingReason.Range, value);
}
