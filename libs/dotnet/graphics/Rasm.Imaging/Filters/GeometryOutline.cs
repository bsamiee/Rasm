using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using UnitsNet;
using Wacton.Unicolour;

namespace Rasm.Imaging.Filters;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record GeometryOutline(float Step = 0.05f, float Alignment = 0f) : IEffect<GeometryOutline>, IDomains<GeometryOutline> {
    public static Seq<DomainRule<GeometryOutline>> Domains { get; } = [
        DomainRule.Of(static (GeometryOutline state) => state.Outer.Width.Value, static _ => Scale.Free with { Usual = Some((0.001d, 0.015d)) }),
    ];

    public Angle CreaseAngle { get; init; } = Angle.FromDegrees(45.6m);
    public ContourStroke Outer { get; init; } = ContourStroke.Default;
    public ContourStroke Inner { get; init; } = ContourStroke.Default with { Width = ShortSideLength.Create(PixelExtent.Reference.Share(1.8d)) };

    public Option<LineClass> Silhouette { get; init; } = LineClass.Outer;

    public Option<LineClass> Crease { get; init; } = LineClass.Inner;
    public Option<LineClass> Object { get; init; } = LineClass.Outer;
    public Option<LineClass> Material { get; init; }

    public Option<MaskOutline> Mask { get; init; }
    public Option<OutlineTaper> Taper { get; init; }
    public Option<Unicolour> Paper { get; init; }

    public static GeometryOutline Default { get; } = new();

    private Seq<(PlaneRole Role, ContourMarks Marks, LineClass Line)> Surfaces
        => Seq<(PlaneRole Role, ContourMarks Marks, Option<LineClass> Line)>(
                (PlaneRole.Depth, new ContourMarks.Silhouette(Step), Silhouette), (PlaneRole.Normal, new ContourMarks.Crease(CreaseAngle), Crease),
                (PlaneRole.ObjectId, new ContourMarks.Identity(), Object), (PlaneRole.MaterialId, new ContourMarks.Identity(), Material))
            .Choose(row => row.Line.Filter(Shows).Map(line => (row.Role, row.Marks, Line: line)));

    private Option<MaskOutline> Masked => Mask.Filter(mask => Shows(mask.Line));

    private Seq<ContourStroke> Strokes => (Surfaces.Map(static row => row.Line) + Masked.Map(static mask => mask.Line).ToSeq()).Distinct().Map(line => Drawn(line).Stroke).Strict();

    private bool Measured => !Surfaces.IsEmpty || (Masked.IsSome && Taper.IsSome) || Strokes.Exists(static stroke => stroke.World.IsSome);

    public EffectNeeds Needs
        => Strokes.Fold(Masked.Map(static mask => mask.Place.Needs).IfNone(EffectNeeds.None), static (needs, stroke) => needs + stroke.Needs)
            + new EffectNeeds { Guides = ((Measured ? Seq(PlaneRole.Depth) : []) + Surfaces.Map(static row => row.Role)).Distinct() };

    private (ContourStroke Stroke, float Alignment) Drawn(LineClass line) => line.Map(outer: (Outer, Alignment), inner: (Inner, 0f));

    private bool Shows(LineClass line) => Drawn(line).Stroke is var stroke && (float)stroke.Width.Value > 0f && stroke.World.ForAll(static across => across != UnitsNet.Length.Zero);

    public Option<EffectReach> Reach(EffectContext context)
        => from reads in context.Reads
           from placed in Masked.Match(Some: mask => mask.Place.Reach(context), None: static () => Some(new EffectReach(0)))
           from strokes in EffectReach.Widest(Strokes, stroke => stroke.Reach(context))
           from sheet in Lined(new Picture.Frame(), context).ToOption()
           from drawn in sheet.Match(Some: filter => reads(filter).ToOption(), None: static () => Some(new EffectReach(0)))
           select (placed | strokes) + drawn;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => Lined(input, context).Map(sheet => sheet.Map(filter => (EffectResult)new EffectResult.Layer(context.Encoded(new Picture.Filtered(input, filter)))));

    private Fin<Option<Outlines>> Lined(Picture input, EffectContext context) {
        bool viewed = Surfaces.Exists(static row => row.Role == PlaneRole.Depth) || Strokes.Exists(static stroke => stroke.World.IsSome);
        return Strokes.IsEmpty && Paper.IsNone ? Option<Outlines>.None :
            from depth in Measured ? context.Required(PlaneRole.Depth).Map(Some) : context.Guide(PlaneRole.Depth)
            from lens in viewed ? context.WholeView.Map(static camera => Some(camera.Lens)) : Option<LensProjection>.None
            from surfaces in Surfaces.Traverse(row => context.Required(row.Role).Map(guide => (row.Line, Source: (row.Marks, Guide: guide)))).As()
            from masked in Masked.Traverse(mask => mask.Place.Plane(input, context)
                .Map(plane => plane.Map<(LineClass Line, (ContourMarks Marks, Picture Guide) Source)>(covered => (mask.Line, (new ContourMarks.Identity(), new Picture.Masked(covered, [
                    new Mask(MaskOperation.Multiply, MaskKey.Lightness(context.Working) with { Levels = Some(new LevelRange(0.5f, None)) }, None, Inverted: false),
                ])))))).As()
            let sources = surfaces + masked.Flatten().ToSeq()
            from lines in toSeq(LineClass.Items)
                .Map(line => (Style: Drawn(line), Sources: sources.Filter(source => source.Line == line).Map(static source => source.Source).Strict()))
                .Filter(static line => !line.Sources.IsEmpty)
                .Traverse(line => line.Style.Stroke.Along(line.Sources, input, context).Map(drawn => drawn with {
                    Alignment = new VaryingNumber(line.Style.Alignment),
                    Taper = Taper.Map(static held => held.Shares),
                })).As()
            select lines.IsEmpty && Paper.IsNone ? None : Some(new Outlines(lines) {
                Depth = depth, Lens = lens, Paper = Paper.Map(context.Working.Linear).IfNone(Vector4.Zero), Window = context.Window,
            });
    }
}

public sealed record MaskOutline(Coverage Place) {
    public static MaskOutline Default { get; } = new(Coverage.Center);

    public LineClass Line { get; init; } = LineClass.Outer;
}

public sealed record ContourStroke {
    public Varying<ShortSideLength> Width { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(3d));
    public Unicolour Color { get; init; } = new(ColourSpace.Rgb, 0d, 0d, 0d);
    public Option<UnitsNet.Length> World { get; init; }

    public Varying<ShortSideLength> Wobble { get; init; } = ShortSideLength.Create(0f);

    [Range(0d, 1d)]
    public Varying<float> Breaks { get; init; } = 0f;

    [Range(0d, 1d)]
    public float Unevenness { get; init; }

    public ShortSideLength Spacing { get; init; } = ShortSideLength.Create(0.018f);

    public int Seed { get; init; }

    public static ContourStroke Default { get; } = new();

    internal EffectNeeds Needs => Width.Needs + Wobble.Needs + Breaks.Needs;

    internal Option<EffectReach> Reach(EffectContext context)
        => EffectReach.Widest(Seq(Width.Follows, Wobble.Follows, Breaks.Follows).Somes(), place => place.Reach(context));

    internal Fin<ContourLine> Along(Seq<(ContourMarks Marks, Picture Guide)> sources, Picture input, EffectContext context)
        => from width in context.Varied(input, Width)
           from wobble in context.Varied(input, Wobble)
           from breaks in context.Varied(input, Breaks)
           select new ContourLine(context.Working.Linear(Color), width, sources) {
               World = World, Wobble = wobble, Breaks = breaks, Spacing = (float)Spacing.Pixels(context.Canvas), Seed = unchecked((uint)Seed),
               Unevenness = Unevenness > 0f ? Some((NoiseSource.Default with { ScaleX = Spacing, ScaleY = Spacing }, context.Seeded(Seed), Unevenness)) : None,
           };
}

public sealed record OutlineTaper([property: Range(0d, double.PositiveInfinity, MinimumIsExclusive = true)] UnitsNet.Length Near) {
    public static OutlineTaper Default { get; } = new(UnitsNet.Length.FromMeters(5));

    public ResponseCurve Profile { get; init; } = ResponseCurve.Identity;

    internal (Field Field, float Maximum) Shares {
        get {
            float near = (float)Near.Meters;
            Field depth = Field.Of(new field_ramp { past = field_repeat.continued, end = Vector3.UnitZ });
            Response<float> profile = new(Profile.Knots.Map(static knot => new Knot<float>(knot.X, knot.Y))) { Blend = Profile.Blend };
            return ((near / Field.Max(depth, near)).Through(profile), profile.Knots.Map(static knot => knot.Value).Max(0f));
        }
    }
}

[SmartEnum<string>]
public sealed partial class LineClass {
    public static readonly LineClass Outer = new("outer");
    public static readonly LineClass Inner = new("inner");
}
