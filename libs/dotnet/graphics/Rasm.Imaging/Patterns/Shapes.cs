using System.ComponentModel;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Pixels;
using UnitsNet;
using Wacton.Unicolour;

namespace Rasm.Imaging.Patterns;

// --- [TYPES] ---------------------------------------------------------------------------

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
        new NoiseBasis.Perlin(PerlinNoise.Create(NoiseDimensions.Four, Octaves.Create(15f, 0.9f, 2f, default), 1.9f, Fractal.RidgedMultifractal, 0f, 74.5f));

    internal float Band(PixelExtent extent) => Feather.Map(feather => DistanceField.Band(feather, extent)).IfNone(1f) / extent.ShortSide;

    public Picture Drawn(DistanceField field, EffectContext context, int seed) {
        Matrix3x2 frame = context.Frame(FieldPlacement.Default);
        return Drawn(context.Field(new ProceduralField.Distance(field, frame)), frame, context, context.Seeded(seed));
    }

    public Picture Drawn(Picture distances, Matrix3x2 frame, EffectContext context, HashSeed seed)
        => context.Field(new ProceduralField.ShapeLayer(
            distances, frame, Outline, Fill, context.Encoding, Band(context.Canvas),
            OutlineOffset.Share, OutlineWidth.Share, Roughness.Share, Inverted, seed, RoughnessFrequency, EdgeNoise));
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
        Copies = new Scatter(ShortSideLength.Create(0.11f), ShortSideLength.Create(0.012f)) { Density = 0.6f, Levels = 3, Sizes = Distribution.PerLevel(0.65f, 3), Lights = Distribution.PerLevel(-0.36f, 3), LightByRank = -1f, Evenness = 0.2f },
        CopyTurn = Angle.FromDegrees(60d),
        CopySpread = Fraction.Clamped(0.45f),
    };

    public Option<ShapeJoin> Join { get; init; }
    public Option<Scatter> Copies { get; init; }

    [Description("Maximum rotation to either side of each copy's nominal angle")]
    public Angle CopyTurn { get; init; }

    [Description("Share by which a draw can shrink each copy")]
    public Fraction CopySpread { get; init; }

    [Description("Thickness of a copy over its width, the least a tilted one narrows to")]
    public Fraction CopyThinness { get; init; } = Fraction.Clamped(0.04f);

    public EffectClock Clock { get; init; } = EffectClock.Default;

    public EffectNeeds Needs => Copies.Map(copies => copies.Timed(Clock)).IfNone(EffectNeeds.None);

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => from first in First.Field(context.Canvas)
           from field in Join.Map(shape => Second.Field(context.Canvas).Map(second => shape.Joined(first, second))).IfNone(first)
           from layer in Copies.Map(copies => Copied(input, context, field, copies)).IfNone(Style.Drawn(field, context, Seed))
           select Some<EffectResult>(new EffectResult.Layer(layer));

    private Fin<Picture> Copied(Picture input, EffectContext context, DistanceField field, Scatter copies) {
        Vector2 center = DistanceField.Point(context.Canvas, First.Placement.Center);
        float radius = float.Max(First.Reach(context.Canvas, center), Join.Map(_ => Second.Reach(context.Canvas, center)).IfNone(0f))
            + Join.Bind(static join => join is ShapeJoin.Combined combined ? combined.Smoothing : None).Share;
        float band = Style.Band(context.Canvas);
        float rim = float.Abs(Style.OutlineOffset.Share) + Style.OutlineWidth.Share + Style.Roughness.Share + band * 0.5f;
        return from valid in Fault.Unless(float.IsFinite(radius) && radius > 0f && float.IsFinite((float)CopyTurn.Radians), ImagingReason.Range, (radius, CopyTurn))
               from elements in context.Scattered(input, copies, Clock.At(context).Held)
               let pixel = 1d / context.Canvas.ShortSide
               from limit in Fault.Unless(elements.Fits(size => double.Max(size, pixel) + rim), ImagingReason.Range, (copies.Size.Value, rim, copies.Spacing, copies.Levels))
               select context.Field(new ProceduralField.ShapeCopies(
                   new DistanceField.Placed(field, -center, Angle.Zero), elements, radius, (float)CopyTurn.Radians, (float)CopySpread, (float)CopyThinness,
                   Style.Outline, Style.Fill, context.Encoding, band, Style.OutlineOffset.Share, Style.OutlineWidth.Share, Style.Roughness.Share, Style.Inverted,
                   context.Seeded(Seed), Style.RoughnessFrequency, Style.EdgeNoise));
    }
}
