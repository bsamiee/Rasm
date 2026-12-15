using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.UI.Editing.Values;
using UnitsNet;
using Wacton.Unicolour;

namespace Rasm.Imaging.Effects.Detail;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record GeometryOutline(float Step = 0.05f, float Alignment = 0f) : IEffect<GeometryOutline> {
    public Angle CreaseAngle { get; init; } = Angle.FromDegrees(45.6m);
    public ContourStroke Outer { get; init; } = ContourStroke.Default;
    public ContourStroke Inner { get; init; } = ContourStroke.Default with { Width = ShortSideLength.Of(1.5d, PixelExtent.Reference) };
    public Option<LineClass> Silhouette { get; init; } = LineClass.Outer;
    public Option<LineClass> Crease { get; init; } = LineClass.Inner;
    public Option<LineClass> Object { get; init; } = LineClass.Outer;
    public Option<LineClass> Material { get; init; }
    public Option<OutlineTaper> Taper { get; init; }
    public Option<Unicolour> Paper { get; init; }
    public BlendingMode Mode { get; init; } = BlendingMode.Normal;

    public static GeometryOutline Default { get; } = new();

    public EffectNeeds Needs => new() { Guides = GuideRole.Depth.Cons(toSeq(OutlineSource.Items).Choose(source => Line(source).Map(_ => source.Role))).Distinct() };

    public Option<LineClass> Line(OutlineSource source) => source.Map(silhouette: Silhouette, crease: Crease, @object: Object, material: Material);

    public (ContourStroke Stroke, float Alignment) Drawn(LineClass line) => line.Map(outer: (Outer, Alignment), inner: (Inner, 0f));

    public Option<ContourMarks> Marks(OutlineSource source, EffectContext context)
        => source.Switch(
            (Outline: this, Context: context),
            silhouette: static held => held.Context.Camera.Map(ContourMarks (camera) => new ContourMarks.Silhouette(camera.Lens, held.Outline.Step)),
            crease: static held => Some<ContourMarks>(new ContourMarks.Crease(held.Outline.CreaseAngle.Radians.ToDouble())),
            @object: static _ => Some<ContourMarks>(new ContourMarks.Identity()),
            material: static _ => Some<ContourMarks>(new ContourMarks.Identity()));

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context)
        => (from depth in context.Guides.Find(GuideRole.Depth)
            let sources = toSeq(OutlineSource.Items).Choose(source =>
                from line in Line(source)
                from guide in context.Guides.Find(source.Role)
                from marks in Marks(source, context)
                select (Line: line, Mark: (marks, guide)))
            where !sources.IsEmpty || Paper.IsSome
            select (Depth: depth, Sources: sources))
            .Traverse(drawn =>
                from taper in Taper.Traverse(held => PixelPass.Table([.. Fraction.Partition(held.Samples).Map(at => new Vector4(new Vector3((float)held.Profile.At(at)), 1f))])
                    .Map(table => (held.Near.Meters.ToDouble(), table))).As()
                from lines in toSeq(LineClass.Items)
                    .Map(line => (Style: Drawn(line), Sources: drawn.Sources.Filter(source => source.Line == line).Map(static source => source.Mark)))
                    .Filter(static line => !line.Sources.IsEmpty)
                    .Traverse(line => ContourWidth.Of(
                            line.Style.Stroke.Width.Pixels(context.Extent), line.Style.Stroke.World.Map(static world => world.Meters.ToDouble()), context.Camera, taper)
                        .Map(width => new ContourLine(line.Sources, line.Style.Alignment, width, context.Encoded(line.Style.Stroke.Color))))
                    .As()
                select (PixelPass)new PixelPass.Filtered(input, new ImageFilter.Outlines(drawn.Depth, lines, Paper.Map(context.Encoded), Mode)))
            .As();
}

public sealed record ContourStroke {
    public ShortSideLength Width { get; init; } = ShortSideLength.Of(3d, PixelExtent.Reference);
    public Unicolour Color { get; init; } = new(ColourSpace.Rgb, 0d, 0d, 0d);
    public Option<Length> World { get; init; }

    public static ContourStroke Default { get; } = new();
}

public sealed record OutlineTaper(Length Near, [property: Range(1, int.MaxValue)] int Samples = 257) {
    public ToneCurve Profile { get; init; } = ToneCurve.Identity;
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
