using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using UnitsNet;
using Wacton.Unicolour;

namespace Rasm.Imaging.Patterns;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record FieldPlacement(UnitPoint Center, Angle Rotation) {
    public static FieldPlacement Default { get; } = new(UnitPoint.Center, Angle.Zero);

    public Matrix3x2 Frame(PixelExtent extent) => DistanceField.Frame(extent, extent.Point(Center.Vector), Rotation);

    internal field_placement Laid(PixelExtent extent)
        => new() {
            basis = field_basis.side, origin = new Vector3(DistanceField.Point(extent, Center) * new Vector2(1f, -1f), 0f), turn = new Vector3(-(float)Rotation.Radians, 0f, 0f),
        };

    public Field Way(PixelExtent extent, Vector2 start, Vector2 end) => Ramp(field_ramp_shape.linear, extent, start, end);
    public Field Radius(PixelExtent extent, Vector2 start, Vector2 end) => Ramp(field_ramp_shape.radial, extent, start, end);
    public Field Turn(PixelExtent extent, Vector2 start, Vector2 end) => Ramp(field_ramp_shape.conic, extent, start, end);

    private RecordField<field_ramp> Ramp(field_ramp_shape shape, PixelExtent extent, Vector2 start, Vector2 end) {
        Matrix3x2 laid = Matrix3x2.CreateRotation((float)Rotation.Radians) * Matrix3x2.CreateTranslation(DistanceField.Point(extent, Center)) * Matrix3x2.CreateScale(1f, -1f);
        return Field.Of(new field_ramp { shape = shape, basis = field_basis.side, start = new Vector3(Vector2.Transform(start, laid), 0f), end = new Vector3(Vector2.Transform(end, laid), 0f) });
    }
}

[SmartEnum<string>]
public sealed partial class ShapeOperation {
    public static readonly ShapeOperation Union = new(Preset.Key(), shading_distance_field.union);
    public static readonly ShapeOperation Difference = new(Preset.Key(), shading_distance_field.difference);
    public static readonly ShapeOperation Intersection = new(Preset.Key(), shading_distance_field.intersection);
    public static readonly ShapeOperation Morph = new(Preset.Key(), shading_distance_field.morph);

    internal shading_distance_field Code { get; }
}

public closed record DistanceField {

    // --- [PRIMITIVES]

    public sealed record Empty : DistanceField;

    public sealed record Shape(ShapePrimitive Settings, Vector2 Half) : DistanceField {
        public static Shape Box(Vector2 half, float roundness = 0f) => new(ShapePrimitive.Default with { Kind = ShapeKind.Box, Roundness = roundness }, half);
    }

    public sealed record Capsule(Vector2 Start, Vector2 End, float From, float To) : DistanceField;

    public sealed record Traced(Picture Distances, Vector2 Half) : DistanceField {
        public float Unit { get; init; }
        public float Level { get; init; }
        public Option<int> Layer { get; init; }
    }

    // --- [OPERATORS]

    public sealed record Placed(DistanceField Field, Vector2 Center, Angle Rotation) : DistanceField;
    public sealed record Inverted(DistanceField Field) : DistanceField;
    public sealed record Outlined(DistanceField Field, float Width) : DistanceField;
    public sealed record Repeated(DistanceField Field, Vector2 Along, Vector2 Up, Vector2 Middle = default) : DistanceField;
    public sealed record Joined(DistanceField First, DistanceField Second, ShapeOperation Operation, float Amount) : DistanceField;

    // --- [GEOMETRY]

    public Fin<Field> Drawn(FieldPlacement placement, PixelExtent extent)
        => from program in DistanceProgram.Of(this, Matrix3x2.CreateScale(1f, -1f))
           let drawn = Field.Of(new field_shape {
               place = placement.Laid(extent), depth = (uint)program.Depth,
               picture = new field_picture_slot { form = program.Distances.Exists(static held => held.Layered) ? field_picture_form.layers : field_picture_form.single },
           })
               .Listing(static (ref held) => ref held.figures, [.. program.Steps.Map(static step => new field_figure { shape = step })])
           select (Field)program.Distances.Fold(drawn, static (shape, distances) => shape.Showing(static (ref held) => ref held.picture, Some<KernelResource>(distances.Picture)));

    public static float Band(ShortSideLength feather, PixelExtent extent) => float.Max((float)feather.Pixels(extent), 1f);

    public static Matrix3x2 Frame(PixelExtent extent, Vector2 center, Angle rotation)
        => Matrix3x2.CreateTranslation(-center) * Matrix3x2.CreateScale(new Vector2(1f, -1f) / extent.ShortSide) * Matrix3x2.CreateRotation(-(float)rotation.Radians);

    public static Vector2 Point(PixelExtent extent, UnitPoint at) => extent.Point(at.Vector - UnitPoint.Center.Vector) * new Vector2(1f, -1f) / extent.ShortSide;

    public static DistanceField HalfPlane(PixelExtent extent, Vector2 edge, Angle facing) {
        float reach = 2f * (extent.Width + extent.Height) / extent.ShortSide;
        (float sine, float cosine) = float.SinCos((float)facing.Radians);
        return new Placed(Shape.Box(new Vector2(reach)), edge - reach * new Vector2(cosine, sine), facing);
    }
}

[SmartEnum<string>]
public sealed partial class ShapeKind {
    public static readonly ShapeKind Ellipse = new(Preset.Key(), static (shape, half) => (shading_distance_field.ellipse, new Vector4(half, shape.Exponent, 0f), new Vector4(shape.Taper, shape.Bend, 0f, 0f)));
    public static readonly ShapeKind Box = new(Preset.Key(), static (shape, half) => (shading_distance_field.box, new Vector4(half, shape.Roundness, 0f), Vector4.Zero));
    public static readonly ShapeKind Polygon = new(Preset.Key(), static (shape, half) => (shading_distance_field.polygon, new Vector4(half, shape.Sides, shape.Inset), new Vector4(shape.Roundness, 0f, 0f, 0f)));
    public static readonly ShapeKind Ring = new(Preset.Key(), static (shape, half) => (shading_distance_field.ellipse, new Vector4(half, shape.Exponent, 1f - shape.Inset), new Vector4(shape.Taper, shape.Bend, 0f, 0f)));
    public static readonly ShapeKind Cross = new(Preset.Key(), static (shape, half) => (shading_distance_field.cross, new Vector4(half, shape.Inset, shape.Roundness), Vector4.Zero));
    public static readonly ShapeKind Heart = new(Preset.Key(), static (_, half) => (shading_distance_field.heart, new Vector4(half, 0f, 0f), Vector4.Zero));
    public static readonly ShapeKind Triangle = new(Preset.Key(), static (shape, half) => (shading_distance_field.triangle, new Vector4(half, shape.Apex, shape.Roundness), Vector4.Zero));

    [UseDelegateFromConstructor]
    internal partial (shading_distance_field Operation, Vector4 First, Vector4 Second) Figure(ShapePrimitive shape, Vector2 half);
}

public sealed record ShapePrimitive(ShapeKind Kind, FieldPlacement Placement, ShortSideLength Width, ShortSideLength Height) {
    public static ShapePrimitive Default { get; } = new(ShapeKind.Ellipse, FieldPlacement.Default, ShortSideLength.Create(0.5f), ShortSideLength.Create(0.5f));

    public float Roundness { get; init; }
    public float Exponent { get; init; } = 2f;

    [Range(-1d, 1d)]
    public float Taper { get; init; }

    public float Bend { get; init; }
    public int Sides { get; init; } = 5;
    public float Inset { get; init; }
    public float Apex { get; init; }
    public bool LongSide { get; init; }

    private float Span => Kind == ShapeKind.Ellipse || Kind == ShapeKind.Ring ? 1f + float.Abs(Taper) + float.Abs(Bend) : 1f;

    public Fin<DistanceField> Field(PixelExtent extent)
        => Sized(Half(extent)).Map(DistanceField (shape) => new DistanceField.Placed(shape, DistanceField.Point(extent, Placement.Center), Placement.Rotation));

    public UnitRect Bounds(PixelExtent extent) {
        Vector2 center = Placement.Center.Vector;
        Vector2 half = Half(extent) * new Vector2(Span, 1f);
        (float sine, float cosine) = float.SinCos((float)Placement.Rotation.Radians);
        Vector2 reach = (float.Abs(cosine) * half + float.Abs(sine) * new Vector2(half.Y, half.X)) * extent.ShortSide / extent.Point(Vector2.One);
        return new UnitRect(UnitPoint.Clamped(center - reach), UnitPoint.Clamped(center + reach));
    }

    public Fin<ShapePrimitive> Filling(UnitRect area, PixelExtent extent) {
        Vector2 reach = extent.Point(Vector2.Abs(area.High.Vector - area.Low.Vector)) / (2f * Scale(extent)) / new Vector2(Span, 1f);
        return from width in ShortSideLength.Of(reach.X, extent)
               from height in ShortSideLength.Of(reach.Y, extent)
               select this with { Width = width, Height = height, Placement = Placement with { Center = area.Center } };
    }

    internal float Reach(PixelExtent extent, Vector2 origin) {
        Vector2 half = Half(extent);
        Vector2 outer = Kind == ShapeKind.Heart
            ? new Vector2(half.X)
            : new Vector2(half.X * float.Max(1f, Kind == ShapeKind.Triangle ? float.Abs(Apex) : Span), half.Y);
        float padding = Kind == ShapeKind.Ellipse ? 0f : float.Max(float.Abs(Roundness), float.Abs(Inset)) * float.Max(half.X, half.Y);
        return Vector2.Distance(origin, DistanceField.Point(extent, Placement.Center)) + outer.Length() + padding;
    }

    internal double Across(PixelExtent extent) {
        Vector2 half = Half(extent);
        return 2d * extent.ShortSide * (Kind == ShapeKind.Polygon || Kind == ShapeKind.Heart ? half.X : float.Min(half.X, half.Y));
    }

    internal Fin<DistanceField.Shape> Sized(Vector2 half) {
        bool solid = Positive(half.X) && Positive(half.Y);
        bool finite = Vector3.AllWhereAllBitsSet(Vector3.IsFinite(new(Roundness, Inset, Apex)));
        bool box = half.X >= 0f && half.Y >= 0f && finite;
        bool oval = solid && Positive(Exponent) && Taper is >= -1f and <= 1f && float.IsFinite(Bend);
        return Fault.Unless(
                Kind.Map(ellipse: oval, box: box, polygon: Sides >= 3 && Positive(half.X) && finite, ring: oval,
                    cross: box && float.IsFinite(half.X) && float.IsFinite(half.Y), heart: Positive(half.X), triangle: solid && finite),
                ImagingReason.Degenerate, (this, half))
            .Map(_ => new DistanceField.Shape(this, half));

        static bool Positive(float value) => value is > 0f and < float.PositiveInfinity;
    }

    private Vector2 Half(PixelExtent extent) => Scale(extent) * new Vector2(Width, Height);
    private float Scale(PixelExtent extent) => LongSide ? extent.Across(1f) : 1f;
}

public sealed record ShapeStyle(Unicolour Outline, bool Inverted) {
    public static ShapeStyle Default { get; } = new(new Unicolour(ColourSpace.Rgb, 0d, 0d, 0d), Inverted: false) { Fill = new Unicolour(ColourSpace.Rgb, 1d, 1d, 1d) };

    public Option<Unicolour> Fill { get; init; }
    public Option<ShortSideLength> OutlineWidth { get; init; }
    public Option<ShortSideLength> OutlineOffset { get; init; }
    public Option<ShortSideLength> Feather { get; init; }
    public Option<ShortSideLength> Roughness { get; init; }

    public NoiseSource EdgeNoise { get; init; } = new(new Perlin { Fractal = Fractal.RidgedMultifractal, Gain = 5.84f }, ShortSideLength.Create(0.4f), ShortSideLength.Create(0.4f)) {
        Octaves = new Octaves { Detail = 15f, Roughness = 0.9f }, Distortion = 0.532f,
    };

    public Fin<Field> Painted(DistanceField shape, PixelExtent extent, HashSeed seed)
        => from drawn in shape.Drawn(FieldPlacement.Default, extent)
           let fill = Fill.Map(Field.Light).IfNone(Vector4.Zero)
           let distance = Inverted ? drawn * -1f : drawn
           let torn = Roughness.Share is 0f ? distance : distance + (EdgeNoise.Share(seed, FieldPlacement.Default, extent) - 0.5f) * (2f * Roughness.Share)
           select Roughness.Share is 0f && Feather.Share is 0f && OutlineWidth.Share is 0f
               ? (Inverted ? 1f - drawn.W : drawn.W) * fill
               : torn.Through(Edge(fill, Field.Light(Outline)));

    internal float Band(PixelExtent extent) => Feather.Map(feather => DistanceField.Band(feather, extent)).IfNone(1f) / extent.ShortSide;

    private Response<Vector4> Edge(Vector4 fill, Vector4 ink) {
        float band = float.Max(Feather.Share, float.ScaleB(1f, -16));
        (float near, float far) = (OutlineOffset.Share, OutlineOffset.Share + OutlineWidth.Share);
        Seq<float> bends = toSeq(new[] { 0f, near, far }.SelectMany(edge => new[] { edge - band / 2f, edge + band / 2f }).Distinct().Order());
        return new(Field.Interpolated(bends.Map(at => new Knot<Vector4>(at, Color(at))), (_, _, at) => Some(Color((float)at)))) { Blend = ResponseBlend.Linear };

        Vector4 Color(float at) {
            float line = Covered(at - far) - Covered(at - near);
            return line * ink + Covered(at) * (1f - line * ink.W) * fill;
        }

        float Covered(float distance) => float.Clamp(0.5f - distance / band, 0f, 1f);
    }
}

public sealed record ShapeJoin {
    public ShapePrimitive Second { get; init; } = ShapePrimitive.Default with { Kind = ShapeKind.Box, Roundness = 0.3f };
    public ShapeOperation Operation { get; init; } = ShapeOperation.Union;
    public Option<ShortSideLength> Smoothing { get; init; }
    public float Progress { get; init; }

    internal Fin<DistanceField> Joined(DistanceField first, PixelExtent extent)
        => Second.Field(extent).Map(DistanceField (second) => new DistanceField.Joined(first, second, Operation, Operation == ShapeOperation.Morph ? Progress : Smoothing.Share));
}

public sealed record Shapes(ShapePrimitive First, ShapeStyle Style, int Seed = 0) : IEffect<Shapes>, IDomains<Shapes> {
    public static Seq<DomainRule<Shapes>> Domains { get; } = [
        DomainRule.Of(static (Shapes state) => state.First.Width, static _ => Scale.Free with { Usual = Some((0.05d, 1d)) }),
    ];

    public static Shapes Default { get; } = new(
        ShapePrimitive.Default with { Width = ShortSideLength.Create(0.28f), Height = ShortSideLength.Create(0.28f) },
        new ShapeStyle(new Unicolour(ColourSpace.Rgb, 1d, 1d, 1d, 0.76d), Inverted: false) { OutlineWidth = ShortSideLength.Create(PixelExtent.Reference.Share(2d)) });

    public static Shapes Stipple { get; } = Default with {
        Style = Default.Style with { Fill = new Unicolour(ColourSpace.Rgb, 0d, 0d, 0d, 0.65d), OutlineWidth = None },
        Copies = new Scatter(ShortSideLength.Create(0.009f), ShortSideLength.Create(0.0036f)) {
            Density = new Varying<float>(1f) {
                Follows = Some<Coverage>(CoverageSource.Light.Default with { Levels = new LevelRange(None, 0.5f), Softness = 2f }),
            },
            Evenness = 0.8f,
        },
    };

    public static Shapes Confetti { get; } = Default with {
        First = Default.First with { Kind = ShapeKind.Box, Height = ShortSideLength.Create(0.13f), Roundness = 0.12f },
        Style = Default.Style with { Fill = new Unicolour(ColourSpace.Rgb, 0.97d, 0.72d, 0.33d, 0.58d), OutlineWidth = None },
        Copies = new Scatter(ShortSideLength.Create(0.11f), ShortSideLength.Create(0.0089f)) {
            Density = 0.6f, Levels = 3, Sizes = Distribution.PerLevel(0.65f, 3), Lights = Distribution.PerLevel(-0.36f, 3), LightByRank = -1f, Evenness = 0.2f,
            SizeVariation = 0.43f, Attitude = new() { Spread = new Vector3(float.Pi / 3f, 0f, 0f) },
        },
    };

    public Option<ShapeJoin> Join { get; init; }
    public Option<Scatter> Copies { get; init; }
    public Fraction CopyThinness { get; init; } = Fraction.Clamped(0.04f);
    public EffectClock Clock { get; init; } = EffectClock.Default;

    public EffectNeeds Needs => Copies.Map(copies => copies.Timed(Clock)).IfNone(EffectNeeds.None);

    public Option<EffectReach> Reach(EffectContext context)
        => Copies.Match(Some: copies => Figure(context).Bind(field => Copied(new Picture.Frame(), context, field, copies)).ToOption().Bind(layer => layer.Reach(context)),
            None: static () => Some(new EffectReach(0)));

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => from field in Figure(context)
           from layer in Copies.Map(copies => Copied(input, context, field, copies).Map(context.Drawn))
               .IfNone(() => Style.Painted(field, context.Canvas, context.Seeded(Seed)).Map(colors => context.Painted(colors)))
           select Some<EffectResult>(new EffectResult.Layer(layer));

    private Fin<DistanceField> Figure(EffectContext context)
        => First.Field(context.Canvas).Bind(first => Join.Map(other => other.Joined(first, context.Canvas)).IfNone(first));

    private Fin<PopulationLayer> Copied(Picture input, EffectContext context, DistanceField field, Scatter copies) {
        Vector2 center = DistanceField.Point(context.Canvas, First.Placement.Center);
        float radius = float.Max(First.Reach(context.Canvas, center), Join.Map(join => join.Second.Reach(context.Canvas, center)).IfNone(0f))
            + Join.Bind(static join => join.Smoothing).Share;
        return from valid in Fault.Unless(float.IsFinite(radius) && radius > 0f, ImagingReason.Range, radius)
               from elements in context.Scattered(input, copies with { Seed = copies.Seed ^ Seed }, Clock.At(context).Held)
               from fill in RampTable.From([Style.Fill.Map(context.Working.Linear).IfNone(Vector4.Zero)])
               select new PopulationLayer(new PointPopulation(elements), fill) {
                   Outline = Some(((DistanceField)new DistanceField.Placed(field, -center, Angle.Zero), radius)), Style = Some((Style, Style.Band(context.Canvas))), Ink = context.Working.Linear(Style.Outline), Thinness = (float)CopyThinness,
               };
    }
}
