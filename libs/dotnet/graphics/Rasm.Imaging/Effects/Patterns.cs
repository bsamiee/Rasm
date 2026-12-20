using System.ComponentModel;
using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Presentation.Editing.Properties;
using Rasm.Presentation.Editing.Quantities;
using Rasm.Presentation.Editing.Values;
using Rasm.Presentation.Media;
using Rasm.Presentation.Styling;
using UnitsNet;
using Wacton.Unicolour;

namespace Rasm.Imaging.Effects;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record FieldPlacement(UnitPoint Center, Angle Rotation) {
    public static FieldPlacement Default { get; } = new(UnitPoint.Center, Angle.Zero);

    public Matrix3x2 Frame(PixelExtent extent) => DistanceField.Frame(extent, extent.Point(Center.Vector), Rotation);

    public Matrix3x2 Shares(PixelExtent extent)
        => Matrix3x2.CreateRotation((float)Rotation.Radians) * Matrix3x2.CreateScale(new Vector2(extent.ShortSide, -extent.ShortSide))
            * Matrix3x2.CreateTranslation(extent.Point(Center.Vector))
            * Matrix3x2.CreateScale(new Vector2(1f / extent.Width, 1f / extent.Height));
}

public sealed record Blackbody(UnitsNet.Temperature Cool, UnitsNet.Temperature Hot) {
    private static readonly Func<(Blackbody Body, float Warm, float Radiance, Gamut Gamut),
    Fin<RampTable>> s_glow = memo(static ((Blackbody Body, float Warm, float Radiance, Gamut Gamut) key) =>
        RampTable.Glow(key.Body.Cool, key.Body.Hot, key.Warm, key.Radiance, key.Gamut, RampSampling.Endpoint, 257));

    public static Blackbody Default { get; } = new(UnitsNet.Temperature.FromKelvins(800d), UnitsNet.Temperature.FromKelvins(2000d));

    public Fin<RampTable> Glow(Gamut gamut, float warm = 0.5f, float radiance = 0f) => s_glow((this, warm, radiance, gamut));
}

[SmartEnum<string>]
public sealed partial class ShapeFit {
    public static readonly ShapeFit ShortSide = new("short-side", static _ => Vector2.One);
    public static readonly ShapeFit LongSide = new("long-side", static extent => new Vector2((float)int.Max(extent.Width, extent.Height) / extent.ShortSide));

    [UseDelegateFromConstructor]
    public partial Vector2 Scale(PixelExtent extent);
}

[SmartEnum<string>]
public sealed partial class ShapeKind {
    public static readonly ShapeKind Ellipse = new("ellipse",
        static (shape, half) => DistanceField.Ellipse.Validated(half, shape.Exponent).Map(static DistanceField (field) => field));
    public static readonly ShapeKind Box = new("box", static Fin<DistanceField> (shape, half) => new DistanceField.Box(half, shape.Roundness));
    public static readonly ShapeKind Polygon = new("polygon",
        static (shape, half) => DistanceField.Polygon.Validated(half, shape.Sides, shape.Inset, shape.Roundness).Map(static DistanceField (field) => field));
    public static readonly ShapeKind Ring = new("ring",
        static (shape, half) => DistanceField.Ellipse.Validated(half, shape.Exponent).Map(DistanceField (outline) => new DistanceField.Ring(outline, shape.Inset)));
    public static readonly ShapeKind Cross = new("cross", static Fin<DistanceField> (shape, half) => new DistanceField.Cross(half, shape.Inset, shape.Roundness));
    public static readonly ShapeKind Heart = new("heart", static (_, half) => DistanceField.Heart.Validated(half).Map(static DistanceField (field) => field));
    public static readonly ShapeKind Triangle = new("triangle",
        static (shape, half) => DistanceField.Triangle.Validated(half, shape.Apex, shape.Roundness).Map(static DistanceField (field) => field));

    [UseDelegateFromConstructor]
    public partial Fin<DistanceField> Field(ShapePrimitive shape, Vector2 half);
}

public sealed record ShapePrimitive(
    ShapeKind Kind, FieldPlacement Placement, ShortSideLength Width, ShortSideLength Height, float Roundness, float Exponent, int Sides, float Inset, float Apex, ShapeFit Fit) {
    public static ShapePrimitive Default { get; } =
        new(ShapeKind.Ellipse, FieldPlacement.Default, ShortSideLength.Create(0.5f), ShortSideLength.Create(0.5f), 0f, 2f, 5, 0f, 0f, ShapeFit.ShortSide);

    internal float Reach(PixelExtent extent, Vector2 origin) {
        Vector2 half = new Vector2(Width, Height) * Fit.Scale(extent);
        Vector2 outer = Kind == ShapeKind.Heart
            ? new Vector2(half.X)
            : new Vector2(half.X * float.Max(1f, Kind == ShapeKind.Triangle ? float.Abs(Apex) : 1f), half.Y);
        float padding = Kind == ShapeKind.Ellipse ? 0f : float.Max(float.Abs(Roundness), float.Abs(Inset)) * float.Max(half.X, half.Y);
        return Vector2.Distance(origin, DistanceField.Point(extent, Placement.Center)) + outer.Length() + padding;
    }

    public Fin<DistanceField> Field(PixelExtent extent)
        => Kind.Field(this, new Vector2(Width, Height) * Fit.Scale(extent)).Map(DistanceField (field) => new DistanceField.Placed(
            field, DistanceField.Point(extent, Placement.Center), Placement.Rotation));

    public UnitRect Bounds(PixelExtent extent) {
        (Vector2 center, Vector2 reach) = (Placement.Center.Vector, new Vector2(Width, Height) * Fit.Scale(extent) * extent.ShortSide / new Vector2(extent.Width, extent.Height));
        return new UnitRect(Within(center - reach), Within(center + reach));
    }

    public Fin<ShapePrimitive> Filling(UnitRect area, PixelExtent extent) {
        Vector2 reach = Vector2.Abs(area.High.Vector - area.Low.Vector) * new Vector2(extent.Width, extent.Height) / (2f * Fit.Scale(extent));
        return from width in ShortSideLength.Of(reach.X, extent)
               from height in ShortSideLength.Of(reach.Y, extent)
               select this with { Width = width, Height = height, Placement = Placement with { Center = Within((area.Low.Vector + area.High.Vector) / 2f) } };
    }

    private static UnitPoint Within(Vector2 at) => new(Fraction.Clamped(at.X), Fraction.Clamped(at.Y));
}

public sealed record ShapeStyle(Unicolour Outline, bool Inverted) {
    public static ShapeStyle Default { get; } = new(new Unicolour(ColourSpace.Rgb, 0d, 0d, 0d), Inverted: false) { Fill = new Unicolour(ColourSpace.Rgb, 1d, 1d, 1d) };

    public Option<Unicolour> Fill { get; init; }
    public Option<ShortSideLength> OutlineWidth { get; init; }
    public Option<ShortSideLength> OutlineOffset { get; init; }
    public Option<ShortSideLength> Feather { get; init; }
    public Option<ShortSideLength> Roughness { get; init; }

    [Description("Cycles of roughness across the short side of the picture")]
    public float RoughnessFrequency { get; init; } = 2.5f;

    public NoiseBasis EdgeNoise { get; init; } =
        new NoiseBasis.Perlin(PerlinNoise.Create(NoiseDimensions.Four, Octaves.Create(15f, 0.9f, 2f), 1.9f, Fractal.RidgedMultifractal, 0f, 74.5f));

    internal float Band(PixelExtent extent) => Feather.Map(feather => DistanceField.Band(feather, extent)).IfNone(1f) / extent.ShortSide;

    public PixelPass Drawn(DistanceField field, EffectContext context, int seed) {
        Matrix3x2 frame = FieldPlacement.Default.Frame(context.Extent);
        return Drawn(context.Field(new ProceduralField.Distance(field, frame)), frame, context, HashSeed.Of(NoiseSequence.Shapes, seed));
    }

    public PixelPass Drawn(PixelPass distances, Matrix3x2 frame, EffectContext context, HashSeed seed)
        => context.Field(new ProceduralField.ShapeLayer(
            distances, frame, Outline, Fill, context.Encoding, Band(context.Extent),
            OutlineOffset.Share, OutlineWidth.Share, Roughness.Share, Inverted, seed, RoughnessFrequency, EdgeNoise));
}

public sealed record GradientFill(
    GradientKind Kind,
    FieldPlacement Placement,
    [property: Description("Distance across from the center where the ramp ends, half the span of a linear ramp")] ShortSideLength Width,
    [property: Description("Distance down from the center where a radial or box ramp ends")] ShortSideLength Height,
    ColorRamp Colors) : IEffect<GradientFill>, IDomains<GradientFill> {
    public static Seq<DomainRule<GradientFill>> Domains { get; } = [
        DomainRule.Of(static (GradientFill state) => state.Width, static _ => Scale.Free with { Usual = Some((0.1d, 1.5d)) }),
    ];

    public static GradientFill Default { get; } = new(GradientKind.Linear, FieldPlacement.Default, ShortSideLength.Create(0.5f), ShortSideLength.Create(0.5f),
        Ramps.Threshold(new Unicolour(ColourSpace.Rgb, 0.39d, 0.58d, 0.93d, 0.3d), Fraction.MinValue, Fraction.MaxValue, eased: true));

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => from sized in Fault.Unless(Width > 0f && Height > 0f, ImagingReason.Range, (Width, Height))
           from colors in RampTable.Integral(Colors, context.Working)
           select Some(context.Layer(new ProceduralField.RampGradient(colors, context.Encoding, Kind, Placement.Frame(context.Extent), new Vector2(Width, Height))));
}

public sealed record CornerGradient(Unicolour TopLeft, Unicolour TopRight, Unicolour BottomRight, Unicolour BottomLeft) : IEffect<CornerGradient> {
    public static CornerGradient Default { get; } = new(
        new Unicolour(ColourSpace.Rgb, 0.86d, 0.57d, 0.39d, 0.28d), Ramps.Clear,
        new Unicolour(ColourSpace.Rgb, 0.38d, 0.63d, 0.8d, 0.24d), Ramps.Clear);

    [Description("Share of quintic easing in the blend between corners")]
    public Fraction Ease { get; init; } = Fraction.MaxValue;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => Some(context.Layer(new ProceduralField.CornerColors(TopLeft, TopRight, BottomRight, BottomLeft, (float)Ease, context.Encoding)));
}

public sealed record ColorPoint(UnitPoint Position, Unicolour Color) {
    public Vector2 Drift { get; init; }

    internal Vector4 At(double seconds) => new(Reflect(Position.Vector.X + Drift.X * seconds), Reflect(Position.Vector.Y + Drift.Y * seconds), 0f, 0f);

    private static float Reflect(double phase) => (float)double.Abs(double.Ieee754Remainder(phase, 2d));
}

public sealed record ColorField(Seq<ColorPoint> Points,
    [property: Description("Strength of the Gaussian falloff per squared short side")] float Falloff = 5f,
    [property: Description("Dither amplitude in 8-bit code steps")] float Grain = 0.8f,
    int Seed = 0) : IEffect<ColorField> {
    public static ColorField Default { get; } = new([
        new ColorPoint(new UnitPoint(Fraction.Clamped(0.2f), Fraction.Clamped(0.2f)), new Unicolour(ColourSpace.Rgb, 0.96d, 0.62d, 0.34d, 0.32d)),
        new ColorPoint(new UnitPoint(Fraction.Clamped(0.8f), Fraction.Clamped(0.75f)), new Unicolour(ColourSpace.Rgb, 0.36d, 0.55d, 0.8d, 0.2d)),
    ]);

    public static ColorField AmbientWash { get; } = Default with {
        Points = Default.Points.Map(static (point, index) => point with { Drift = new Vector2(0.04f, -0.025f) * (index is 0 ? 1f : -1f) }),
    };

    public EffectClock Clock { get; init; } = EffectClock.Default;

    public EffectNeeds Needs => Points.Exists(static point => point.Drift != Vector2.Zero) ? Clock.Needs : EffectNeeds.None;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => from values in Fault.Unless(!Points.IsEmpty && Falloff >= 0f && float.IsFinite(Falloff) && float.IsFinite(Grain) && Grain >= 0f
                && Points.ForAll(static point => float.IsFinite(point.Drift.X) && float.IsFinite(point.Drift.Y)), ImagingReason.Range, (Points.Count, Falloff, Grain))
           let time = Clock.At(context).Held.TotalSeconds
           let hue = Points.OrderByDescending(static point => point.Color.Oklch.C * point.Color.Alpha.A).First().Color.Oklch.H is var lead && double.IsFinite(lead) ? lead : 0d
           from points in PixelPass.Table([.. Points.Bind(point => {
               Oklch color = point.Color.Oklch;
               double angle = double.IsFinite(color.H) ? color.H : hue;
               float turn = (float)double.DegreesToRadians(double.Ieee754Remainder(angle - hue, 360d));
               return Seq(point.At(time), new Vector4((float)color.L, (float)color.C, turn, (float)point.Color.Alpha.A));
           })])
           let encoding = new ColorEncoding(Gamut.StandardRgb, new Transfer.Linear()).To(context.Encoding)
           select Some(context.Layer(
               new ProceduralField.ColorFieldLayer(points, Falloff, Grain, (float)double.DegreesToRadians(hue), HashSeed.Of(NoiseSequence.Shapes, Seed)),
               layer => new PixelPass.Point(layer, encoding)));
}

public sealed record Stripes(
    WaveProfile Profile,
    FieldPlacement Placement,
    ShortSideLength Wavelength,
    [property: Description("Angle folding the stripes into chevrons about the vertical axis of their placement")] Angle Bend,
    [property: Description("Start of the first wave in turns")] float Phase,
    [property: Description("Waves passing per second")] float Speed,
    ColorRamp Colors) : IEffect<Stripes>, IDomains<Stripes> {
    public static Seq<DomainRule<Stripes>> Domains { get; } = [
        DomainRule.Of(static (Stripes state) => state.Wavelength, static _ => Scale.Free with { Usual = Some((0.02d, 0.5d)) }),
    ];

    public static Stripes Default { get; } = new(WaveProfile.Sine, FieldPlacement.Default, ShortSideLength.Create(float.Tau / 20f), Angle.Zero, 0f, 0f,
        Ramps.Threshold(new Unicolour(ColourSpace.Rgb, 1d, 1d, 1d, 0.4d), Fraction.MinValue, Fraction.MaxValue));

    [Description("Share of a square-wave period occupied by the last ramp color")]
    public Fraction Duty { get; init; } = Fraction.Half;

    [Description("Blend from straight or bent stripes to concentric rings")]
    public Fraction Radial { get; init; }

    public static Stripes Rings { get; } = Default with { Radial = Fraction.MaxValue };

    public EffectClock Clock { get; init; } = EffectClock.Default;

    public EffectNeeds Needs
        => Speed switch {
            0f => EffectNeeds.None,
            _ => Clock.Needs,
        };

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => from span in Fault.Unless(Wavelength > 0f, ImagingReason.Range, Wavelength)
           from colors in RampTable.Levels(Colors, context.Working)
           let time = Clock.At(context).Held.TotalSeconds
           let travel = Speed * time
           let start = Phase % 1f + travel % 1d + double.FusedMultiplyAdd(Speed, time, -travel) % 1d
           select Some(context.Layer(new ProceduralField.Stripes(
               colors, context.Encoding, Profile, Placement.Frame(context.Extent), Bend, Wavelength, (float)(start - double.Floor(start)), (float)Duty, (float)Radial)));
}

public sealed record Grid(
    GridPattern Pattern,
    FieldPlacement Placement,
    [property: Description("Height of a row of cells")] ShortSideLength Cell,
    [property: Description("Brick width over cell height")] Factor Aspect,
    [property: Description("Shift of alternate rows as a share of a brick")] float Offset,
    Unicolour LineColor,
    Unicolour CellColor,
    [property: Description("Color of alternate checks, which each brick blends toward by a seeded draw")] Unicolour AlternateColor,
    int Seed = 0) : IEffect<Grid>, IDomains<Grid> {
    public static Seq<DomainRule<Grid>> Domains { get; } = [
        DomainRule.Of(static (Grid state) => state.Cell, static _ => Scale.Free with { Usual = Some((0.02d, 0.5d)) }),
    ];

    public static Grid Default { get; } = new(
        GridPattern.Lines, FieldPlacement.Default, ShortSideLength.Create(1f / 8f), Factor.Unit, 0f, new Unicolour(ColourSpace.Rgb, 1d, 1d, 1d, 0.48d),
        new Unicolour(ColourSpace.Rgb, 0.10d, 0.14d, 0.18d, 0.17d), new Unicolour(ColourSpace.Rgb, 0.88d, 0.83d, 0.72d, 0.23d)) {
        LineWidth = ShortSideLength.Create(PixelExtent.Reference.Share(1.5d)),
    };

    public Option<ShortSideLength> LineWidth { get; init; }

    [Description("Offset every N rows, 0 keeps all rows aligned")]
    public int OffsetPeriod { get; init; } = 2;

    [Description("Width multiplier for shortened rows")]
    public Factor Squash { get; init; } = Factor.Unit;

    [Description("Shorten every N rows, 0 keeps all rows the same width")]
    public int SquashPeriod { get; init; }

    [Description("Share of alternate color available to a randomly colored cell")]
    public Fraction ColorSpread { get; init; } = Fraction.MaxValue;

    [Description("Width over which lines and cell edges soften, one pixel when none")]
    public Option<ShortSideLength> Feather { get; init; }

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context) {
        Matrix3x2 frame = Placement.Frame(context.Extent);
        return new BrickPattern(
                Cell, Cell * (float)Aspect, Offset, OffsetPeriod, (float)Squash, SquashPeriod, LineWidth.Share,
                Feather.Map(feather => DistanceField.Band(feather, context.Extent)).IfNone(1f) / context.Extent.ShortSide)
            .Fitted(frame, context.Extent)
            .Map(lattice => Some(context.Layer(new ProceduralField.Grid(
                Pattern, lattice, frame, LineColor, CellColor, AlternateColor, context.Encoding, HashSeed.Of(NoiseSequence.Grid, Seed), (float)ColorSpread))));
    }
}

[SmartEnum<string>]
public sealed partial class ShapeOperation {
    public static readonly ShapeOperation Union = new("union", static (first, second, smoothing) => new DistanceField.Union(first, second, smoothing));
    public static readonly ShapeOperation Difference = new("difference", static (first, second, smoothing) => new DistanceField.Difference(first, second, smoothing));
    public static readonly ShapeOperation Intersection = new("intersection", static (first, second, smoothing) => new DistanceField.Intersection(first, second, smoothing));

    [UseDelegateFromConstructor]
    public partial DistanceField Join(DistanceField first, DistanceField second, float smoothing);
}

public closed record ShapeJoin {
    public sealed record Combined : ShapeJoin {
        public ShapeOperation Operation { get; init; } = ShapeOperation.Union;
        [Description("Width over which the two shapes blend where they meet")]
        public Option<ShortSideLength> Smoothing { get; init; }
    }

    public sealed record Morphed([property: Description("0 draws the first shape, 1 the second")] float Progress = 0f) : ShapeJoin;

    public DistanceField Joined(DistanceField first, DistanceField second)
        => this switch {
            Combined { Operation: var operation, Smoothing: var smoothing } => operation.Join(first, second, smoothing.Share),
            Morphed { Progress: var progress } => new DistanceField.Morph(first, second, progress),
        };
}

public sealed record Shapes(ShapePrimitive First, ShapePrimitive Second, ShapeStyle Style, int Seed = 0) : IEffect<Shapes>, IDomains<Shapes> {
    public static Seq<DomainRule<Shapes>> Domains { get; } = [
        DomainRule.Of(static (Shapes state) => state.First.Width, static _ => Scale.Free with { Usual = Some((0.05d, 1d)) }),
    ];

    public static Shapes Default { get; } = new(
        ShapePrimitive.Default with { Width = ShortSideLength.Create(0.28f), Height = ShortSideLength.Create(0.28f) },
        ShapePrimitive.Default with { Kind = ShapeKind.Box, Roundness = 0.3f },
        new ShapeStyle(new Unicolour(ColourSpace.Rgb, 1d, 1d, 1d, 0.76d), Inverted: false) { OutlineWidth = ShortSideLength.Create(PixelExtent.Reference.Share(2d)) });

    public static Shapes Stipple { get; } = Default with {
        Style = Default.Style with { Fill = new Unicolour(ColourSpace.Rgb, 0d, 0d, 0d, 0.65d), OutlineWidth = None },
        Copies = new Scatter(ShortSideLength.Create(0.009f), ShortSideLength.Create(0.0036f)) {
            Density = new Varying<float>(1f) {
                Follows = Some<Coverage>(CoverageSource.Light.Default with { Levels = new LevelRange(float.NegativeInfinity, 0.5f), Softness = 2f }),
            },
            Evenness = 0.8f,
        },
    };

    public static Shapes Confetti { get; } = Default with {
        First = Default.First with { Kind = ShapeKind.Box, Height = ShortSideLength.Create(0.13f), Roundness = 0.12f },
        Style = Default.Style with { Fill = new Unicolour(ColourSpace.Rgb, 0.97d, 0.72d, 0.33d, 0.58d), OutlineWidth = None },
        Copies = new Scatter(ShortSideLength.Create(0.11f), ShortSideLength.Create(0.012f)) { Density = 0.6f, Levels = 3, Growth = 0.65f, Rise = -0.36f, Evenness = 0.2f },
        CopyTurn = Angle.FromDegrees(60d),
        CopySpread = Fraction.Clamped(0.45f),
    };

    public Option<ShapeJoin> Join { get; init; }
    public Option<Scatter> Copies { get; init; }

    [Description("Maximum rotation to either side of each copy's nominal angle")]
    public Angle CopyTurn { get; init; }

    [Description("Share by which a draw can shrink each copy")]
    public Fraction CopySpread { get; init; }

    public EffectClock Clock { get; init; } = EffectClock.Default;

    public EffectNeeds Needs => Copies.Map(copies => copies.Timed(Clock)).IfNone(EffectNeeds.None);

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => from first in First.Field(context.Extent)
           from field in Join.Map(shape => Second.Field(context.Extent).Map(second => shape.Joined(first, second))).IfNone(first)
           from layer in Copies.Map(copies => Copied(input, context, field, copies)).IfNone(Style.Drawn(field, context, Seed))
           select Some<EffectResult>(new EffectResult.Layer(layer));

    private Fin<PixelPass> Copied(PixelPass input, EffectContext context, DistanceField field, Scatter copies) {
        Vector2 center = DistanceField.Point(context.Extent, First.Placement.Center);
        float radius = float.Max(First.Reach(context.Extent, center), Join.Map(_ => Second.Reach(context.Extent, center)).IfNone(0f))
            + Join.Bind(static join => join is ShapeJoin.Combined combined ? combined.Smoothing : None).Share;
        float band = Style.Band(context.Extent);
        float rim = float.Abs(Style.OutlineOffset.Share) + Style.OutlineWidth.Share + Style.Roughness.Share + band * 0.5f;
        return from valid in Fault.Unless(float.IsFinite(radius) && radius > 0f && float.IsFinite((float)CopyTurn.Radians), ImagingReason.Range, (radius, CopyTurn))
               from elements in context.Scattered(input, copies, NoiseSequence.Shapes, Clock.At(context).Held)
               let pixel = 1d / context.Extent.ShortSide
               from limit in Fault.Unless(
                   double.Max(elements.Largest(0), pixel) + rim <= 2d * elements.Spacing
                       && double.Max(elements.Largest(elements.Levels - 1), pixel) + rim <= double.ScaleB(elements.Spacing, elements.Levels),
                   ImagingReason.Range, (copies.Size.Value, rim, copies.Spacing, copies.Levels))
               select context.Field(new ProceduralField.ShapeCopies(
                   new DistanceField.Placed(field, -center, Angle.Zero), elements, radius, (float)CopyTurn.Radians, (float)CopySpread,
                   Style.Outline, Style.Fill, context.Encoding, band, Style.OutlineOffset.Share, Style.OutlineWidth.Share, Style.Roughness.Share, Style.Inverted,
                   HashSeed.Of(NoiseSequence.Shapes, Seed), Style.RoughnessFrequency, Style.EdgeNoise));
    }
}

public sealed record Letterbox(ShapeStyle Style, int Seed = 0) : IEffect<Letterbox> {
    public static Letterbox Default { get; } =
        new(ShapeStyle.Default with { Fill = new Unicolour(ColourSpace.Rgb, 0d, 0d, 0d), Inverted = true }) { Aspect = Factor.Clamped(2.39f) };

    public static Letterbox FilmGate { get; } = Default with {
        Aspect = None,
        Inset = ShortSideLength.Create(PixelExtent.Reference.Share(40d)),
        Radius = ShortSideLength.Create(PixelExtent.Reference.Share(40d)),
        Style = Default.Style with {
            Feather = ShortSideLength.Create(PixelExtent.Reference.Share(10d / 3d * double.Sqrt(double.Tau))),
            Roughness = ShortSideLength.Create(PixelExtent.Reference.Share(6d)),
        },
    };

    [Description("Width over height of the window, the frame's own when none")]
    public Option<Factor> Aspect { get; init; }

    [Description("Margin between the frame's edges and the window")]
    public Option<ShortSideLength> Inset { get; init; }

    [Description("Corner radius of the window, up to its shorter half")]
    public Option<ShortSideLength> Radius { get; init; }

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context) {
        Vector2 frame = new Vector2(context.Extent.Width, context.Extent.Height) / context.Extent.ShortSide;
        return Some<EffectResult>(new EffectResult.Layer(Style.Drawn(
            (Aspect.Map(static aspect => (float)aspect).Map(aspect => Vector2.Min(frame, new Vector2(frame.Y * aspect, frame.X / aspect)))
                .IfNone(frame) / 2f - new Vector2(Inset.Share)) switch {
                    var half when Vector2.GreaterThanAll(half, Vector2.Zero) => new DistanceField.Box(half, float.Min(Radius.Share / float.Min(half.X, half.Y), 1f)),
                    _ => new DistanceField.Empty(),
                },
            context,
            Seed)));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Ramps {
    internal static Unicolour Clear { get; } = new(ColourSpace.Rgb, 0d, 0d, 0d, 0d);

    public static ColorRamp White { get; } = Solid(new Unicolour(ColourSpace.Rgb, 1d, 1d, 1d));

    public static ColorRamp Grayscale { get; } =
        Linear(new Stop(new ColorValue.Fixed(new Unicolour(ColourSpace.Rgb, 0d, 0d, 0d)), Fraction.MinValue),
            new Stop(new ColorValue.Fixed(new Unicolour(ColourSpace.Rgb, 1d, 1d, 1d)), Fraction.MaxValue));

    public static ColorRamp Solid(Unicolour color) => Linear(new Stop(new ColorValue.Fixed(color), Fraction.MinValue));

    public static ColorRamp Threshold(Unicolour color, Fraction low, Fraction high, bool eased = false)
        => Linear(new Stop(new ColorValue.Fixed(color) { Alpha = Fraction.MinValue }, low),
            new Stop(new ColorValue.Fixed(color), high)) with { Easing = eased ? Easing.Smoothstep : Easing.Linear };

    public static ColorRamp Sampled(Func<Fraction, Unicolour> color, params ReadOnlySpan<float> at)
        => Linear([.. at.ToArray().Select(Fraction.Clamped).Select(position => new Stop(new ColorValue.Fixed(color(position)), position))]);

    public static float Share(float value, float low, float high) => float.Clamp((value - low) / (high - low), 0f, 1f);

    private static ColorRamp.Smooth Linear(params Seq<Stop> stops) => new(stops) { Space = ColourSpace.RgbLinear };
}
