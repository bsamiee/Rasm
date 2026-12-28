using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Masks;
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
                new EffectNeeds { Guides = GuideRole.Depth.Cons(sources.Map(static item => item.Source.Role)).Distinct() },
                (needs, item) => needs + Drawn(item.Line).Stroke.Width.Needs),
        };

    public Option<LineClass> Line(OutlineSource source) => source.Map(silhouette: Silhouette, crease: Crease, @object: Object, material: Material);

    public (ContourStroke Stroke, float Alignment) Drawn(LineClass line) => line.Map(outer: (Outer, Alignment), inner: (Inner, 0f));

    public Option<ContourMarks> Marks(OutlineSource source, EffectContext context)
        => source.Switch(
            (Outline: this, Context: context),
            silhouette: static held => held.Context.Camera.Map(ContourMarks (camera) => new ContourMarks.Silhouette(camera.Lens, held.Outline.Step)),
            crease: static held => Some<ContourMarks>(new ContourMarks.Crease(held.Outline.CreaseAngle.Radians.ToDouble())),
            @object: static _ => Some<ContourMarks>(new ContourMarks.Identity()),
            material: static _ => Some<ContourMarks>(new ContourMarks.Identity()));

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) {
        Seq<(OutlineSource Source, LineClass Line)> sources = Sources.Strict();
        return sources.IsEmpty && Paper.IsNone ? Option<EffectResult>.None :
            from depth in context.Required(GuideRole.Depth)
            from marks in sources.Traverse(item =>
                from guide in item.Source.Role == GuideRole.Depth ? depth : context.Required(item.Source.Role)
                from mark in Marks(item.Source, context).ToFin(Fault.Of(ImagingReason.Missing, nameof(context.Camera)))
                select (item.Line, Mark: (mark, guide))).As()
            from taper in Taper.Filter(_ => !sources.IsEmpty).Traverse(held =>
                Picture.Table([.. Fraction.Partition(held.Samples).Map(at => new Vector4(new Vector3((float)held.Profile.At(at)), 1f))])
                    .Map(table => (held.Near.Meters.ToDouble(), table))).As()
            from lines in toSeq(LineClass.Items)
                .Map(line => (Style: Drawn(line), Sources: marks.Filter(source => source.Line == line).Map(static source => source.Mark).Strict()))
                .Filter(static line => !line.Sources.IsEmpty)
                .Traverse(line =>
                    from pixels in context.Varied(input, line.Style.Stroke.Width)
                    from width in ContourWidth.Of(pixels, line.Style.Stroke.World.Map(static world => world.Meters.ToDouble()), context.Camera, taper)
                    select new ContourLine(line.Sources, line.Style.Alignment, width, context.Encoded(line.Style.Stroke.Color)) {
                        Wobble = (float)line.Style.Stroke.Wobble.Pixels(context.Canvas), Breaks = line.Style.Stroke.Breaks,
                        Spacing = (float)line.Style.Stroke.Spacing.Pixels(context.Canvas), Seed = line.Style.Stroke.Seed,
                    })
                .As()
            select Some<EffectResult>(new EffectResult.Layer(new Picture.Filtered(
                input, new ImageFilter.Outlines(depth, lines, Paper.Map(context.Encoded).IfNone(() => new SignalLight(Vector4.Zero, context.Signal.Encode))))));
    }
}

public sealed record ContourStroke {
    public Varying<ShortSideLength> Width { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(3d));
    public Unicolour Color { get; init; } = new(ColourSpace.Rgb, 0d, 0d, 0d);
    public Option<UnitsNet.Length> World { get; init; }

    [Description("Maximum drift of the centerline")]
    public ShortSideLength Wobble { get; init; } = ShortSideLength.Create(0f);

    [Description("Share of the stroke left as gaps")]
    [Range(0d, 1d)]
    public float Breaks { get; init; }

    [Description("Length over which the centerline drifts or breaks")]
    public ShortSideLength Spacing { get; init; } = ShortSideLength.Create(0.018f);

    public int Seed { get; init; }

    public static ContourStroke Default { get; } = new();
}

public sealed record OutlineTaper(UnitsNet.Length Near, [property: Range(1, int.MaxValue)] int Samples = 257) {
    public ResponseCurve Profile { get; init; } = ResponseCurve.Identity;
}

[SmartEnum<string>]
public sealed partial class LineClass {
    public static readonly LineClass Outer = new("outer");
    public static readonly LineClass Inner = new("inner");
}

[SmartEnum<string>]
public sealed partial class OutlineSource {
    public static readonly OutlineSource Silhouette = new("silhouette", GuideRole.Depth);
    public static readonly OutlineSource Crease = new("crease", GuideRole.Normal);
    public static readonly OutlineSource Object = new("object", GuideRole.ObjectId);
    public static readonly OutlineSource Material = new("material", GuideRole.MaterialId);

    public GuideRole Role { get; }
}
