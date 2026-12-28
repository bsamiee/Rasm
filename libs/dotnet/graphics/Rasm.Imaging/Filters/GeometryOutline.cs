using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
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
    public Option<OutlineTaper> Taper { get; init; }
    public Option<Unicolour> Paper { get; init; }

    public static GeometryOutline Default { get; } = new();

    private Seq<(OutlineSource Source, LineClass Line)> Sources
        => toSeq(OutlineSource.Items).Choose(source => Line(source).Filter(line => {
            ContourStroke stroke = Drawn(line).Stroke;
            return (float)stroke.Width.Value > 0f && stroke.World.ForAll(static world => world != UnitsNet.Length.Zero);
        }).Map(line => (source, line)));

    public EffectNeeds Needs
        => Sources.Strict() switch {
            [] when Paper.IsNone => EffectNeeds.None,
            var sources => sources.Fold(
                new EffectNeeds { Guides = PlaneRole.Depth.Cons(sources.Map(static item => item.Source.Role)).Distinct() },
                (needs, item) => needs + Drawn(item.Line).Stroke.Needs),
        };

    public Option<LineClass> Line(OutlineSource source) => source.Map(silhouette: Silhouette, crease: Crease, @object: Object, material: Material);

    public (ContourStroke Stroke, float Alignment) Drawn(LineClass line) => line.Map(outer: (Outer, Alignment), inner: (Inner, 0f));

    public ContourMarks Marks(OutlineSource source)
        => source.Switch(this,
            silhouette: static ContourMarks (outline) => new ContourMarks.Silhouette(outline.Step),
            crease: static outline => new ContourMarks.Crease(outline.CreaseAngle),
            @object: static _ => new ContourMarks.Identity(),
            material: static _ => new ContourMarks.Identity());

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) {
        Seq<(OutlineSource Source, LineClass Line)> sources = Sources.Strict();
        bool viewed = sources.Exists(item => item.Source == OutlineSource.Silhouette || Drawn(item.Line).Stroke.World.IsSome);
        return sources.IsEmpty && Paper.IsNone ? Option<EffectResult>.None :
            from depth in context.Required(PlaneRole.Depth)
            from lens in viewed ? context.View.Map(static camera => Some(camera.Lens)) : Fin.Succ(Option<Projection>.None)
            from guides in sources.Traverse(item => (item.Source.Role == PlaneRole.Depth ? depth : context.Required(item.Source.Role))
                .Map(guide => (item.Line, Source: (Marks(item.Source), guide)))).As()
            from lines in toSeq(LineClass.Items)
                .Map(line => (Style: Drawn(line), Sources: guides.Filter(source => source.Line == line).Map(static source => source.Source).Strict()))
                .Filter(static line => !line.Sources.IsEmpty)
                .Traverse(line => line.Style.Stroke.Along(line.Sources, input, context).Map(drawn => drawn with {
                    Alignment = new VaryingNumber(line.Style.Alignment), Taper = Taper.Map(static held => held.Shares).IfNone([]),
                })).As()
            select Some<EffectResult>(new EffectResult.Layer(context.Encoded(new Picture.Filtered(input, new ImageFilter.Outlines(lines) {
                Depth = Some(depth), Lens = lens, Paper = Paper.Map(context.Working.Linear).IfNone(Vector4.Zero),
            }))));
    }
}

public sealed record ContourStroke {
    public Varying<ShortSideLength> Width { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(3d));
    public Unicolour Color { get; init; } = new(ColourSpace.Rgb, 0d, 0d, 0d);
    public Option<UnitsNet.Length> World { get; init; }

    [Description("Maximum drift of the centerline")]
    public Varying<ShortSideLength> Wobble { get; init; } = ShortSideLength.Create(0f);

    [Description("Share of the stroke left as gaps")]
    [Range(0d, 1d)]
    public Varying<float> Breaks { get; init; } = 0f;

    [Description("Share of its width by which the stroke swells and thins, as under a hand")]
    [Range(0d, 1d)]
    public float Unevenness { get; init; }

    [Description("Length over which the stroke drifts, breaks or swells")]
    public ShortSideLength Spacing { get; init; } = ShortSideLength.Create(0.018f);

    public int Seed { get; init; }

    public static ContourStroke Default { get; } = new();

    internal EffectNeeds Needs => Width.Needs + Wobble.Needs + Breaks.Needs;

    internal Fin<ContourLine> Along(Seq<(ContourMarks Marks, Picture Guide)> sources, Picture input, EffectContext context)
        => from width in context.Varied(input, Width)
           from wobble in context.Varied(input, Wobble)
           from breaks in context.Varied(input, Breaks)
           select new ContourLine(context.Working.Linear(Color), width, sources) {
               World = World, Wobble = wobble, Breaks = breaks, Spacing = (float)Spacing.Pixels(context.Canvas), Seed = unchecked((uint)Seed),
               Unevenness = Unevenness > 0f ? Some((NoiseSource.Default with { ScaleX = Spacing, ScaleY = Spacing }, context.Seeded(Seed), Unevenness)) : None,
           };
}

[Description("Lines that thin with their distance, as a share the profile gives for the near distance over their own")]
public sealed record OutlineTaper(UnitsNet.Length Near) {
    private const int Halvings = 10;
    private const int Steps = 4;

    public ResponseCurve Profile { get; init; } = ResponseCurve.Identity;

    internal Seq<(UnitsNet.Length Depth, float Share)> Shares
        => toSeq(Range(0, Halvings * Steps + 1)).Map(step => double.Exp2((double)step / Steps))
            .Map(times => (UnitsNet.Length.FromMeters(Near.Meters.ToDouble() * times), (float)Profile.At(Fraction.Clamped((float)(1d / times))))).Strict();
}

[SmartEnum<string>]
public sealed partial class LineClass {
    public static readonly LineClass Outer = new("outer");
    public static readonly LineClass Inner = new("inner");
}

[SmartEnum<string>]
public sealed partial class OutlineSource {
    public static readonly OutlineSource Silhouette = new("silhouette", PlaneRole.Depth);
    public static readonly OutlineSource Crease = new("crease", PlaneRole.Normal);
    public static readonly OutlineSource Object = new("object", PlaneRole.ObjectId);
    public static readonly OutlineSource Material = new("material", PlaneRole.MaterialId);

    public PlaneRole Role { get; }
}
