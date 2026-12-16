using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.UI.Editing.Values;
using UnitsNet;
using Wacton.Unicolour;

namespace Rasm.Imaging.Effects;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Denoise(DenoiseQuality Quality = DenoiseQuality.High) : IEffect<Denoise> {
    public DenoisePasses Guides { get; init; } = DenoisePasses.AlbedoNormal;
    public GuidePrefilter Prefilter { get; init; } = GuidePrefilter.Accurate;

    public static Denoise Default { get; } = new();

    public EffectNeeds Needs => new() { Guides = Guides.Roles };

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => (context.Rendering, context.Guides.Intersect(Guides.Roles)) switch {
            (true, _) => Option<EffectResult>.None,
            (false, var found) => Some<EffectResult>(new PixelPass.Denoised(
                input,
                new DenoiseFilter.Beauty(found.Find(GuideRole.Albedo).Map(albedo => Prefilter.Cleaned(new DenoiseGuides(albedo, found.Find(GuideRole.Normal), Clean: false), Quality))),
                Quality)),
        };
}

[SmartEnum<string>]
public sealed partial class DenoisePasses {
    public static readonly DenoisePasses Beauty = new("none", []);
    public static readonly DenoisePasses Albedo = new("albedo", [GuideRole.Albedo]);
    public static readonly DenoisePasses AlbedoNormal = new("albedo-normal", [GuideRole.Albedo, GuideRole.Normal]);

    public Seq<GuideRole> Roles { get; }
}

[SmartEnum<string>]
public sealed partial class GuidePrefilter {
    public static readonly GuidePrefilter Off = new("off", static (guides, _) => guides with { Clean = true });
    public static readonly GuidePrefilter Fast = new("fast", static (guides, _) => guides);
    public static readonly GuidePrefilter Accurate = new("accurate", static (guides, quality) => guides.Prefiltered(quality));

    [UseDelegateFromConstructor]
    public partial DenoiseGuides Cleaned(DenoiseGuides guides, DenoiseQuality quality);
}

public sealed record Clarity(float Highlights = 1f, float Shadows = 1f, float Detail = 1f) : IEffect<Clarity> {
    public ShortSideLength Cell { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(64d));
    public ShortSideLength Surround { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(160d));

    public static Clarity Default { get; } = new();

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => this switch {
            { Highlights: 1f, Shadows: 1f, Detail: 1f } => Option<EffectResult>.None,
            _ => Some<EffectResult>(new PixelPass.Filtered(
                input, new ImageFilter.LocalTone(Highlights, Shadows, Detail, Cell.Pixels(context.Extent), Surround.Pixels(context.Extent), context.Working))),
        };
}

public sealed record Sharpen(float Sharpness = 0f) : IEffect<Sharpen> {
    public static Sharpen Default { get; } = new();

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => Sharpness switch {
            0f => Option<EffectResult>.None,
            _ => Some<EffectResult>(LocalContrast.Sharpened(input, Sharpness, context.Exposure, context.Working)),
        };
}

public closed record Painterly : IEffect<Painterly> {
    public sealed record Classic : Painterly;

    public sealed record Anisotropic(float Sharpness = 1f, float Eccentricity = 1f) : Painterly {
        public ShortSideLength Uniformity { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(4d));
    }

    public ShortSideLength Size { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(6d));

    public static Painterly Default { get; } = new Anisotropic();

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => this switch {
            Classic => double.Floor(Size.Pixels(context.Extent)) switch {
                0d => Option<EffectResult>.None,
                var radius => Some<EffectResult>(Kuwahara.Quadrants(input, radius)),
            },
            Anisotropic anisotropic => Kuwahara.Sectors(
                    input, Size.Pixels(context.Extent), anisotropic.Uniformity.Pixels(context.Extent) / 3d, anisotropic.Sharpness, anisotropic.Eccentricity)
                .Map(static pass => Some<EffectResult>(pass)),
        };
}

public sealed record EdgeDetect : IEffect<EdgeDetect> {
    public EdgeOperator Operator { get; init; } = EdgeOperator.Kirsch;
    public EdgeChannel Source { get; init; } = EdgeChannel.Luma;
    public EdgeRendering Rendering { get; init; } = new EdgeRendering.Lines { Fill = new Unicolour(ColourSpace.Rgb, 0d, 0d, 0d) };
    public Option<ShortSideLength> Softening { get; init; }

    public static EdgeDetect Default { get; } = new();

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => Rendering.Rendered(input, Operator.Detected(input, Source.Plane(context.Working), Softening.Pixels(context.Extent)), context);
}

public closed record EdgeRendering {
    public sealed record Magnitude : EdgeRendering;

    public sealed record Lines(float Threshold = 0.1f) : EdgeRendering {
        public Unicolour Line { get; init; } = new(ColourSpace.Rgb, 1d, 1d, 1d);
        public Option<Unicolour> Fill { get; init; }
        public Option<ShortSideLength> Width { get; init; } = Some(ShortSideLength.Create(PixelExtent.Reference.Share(1d)));
    }

    public Option<EffectResult> Rendered(PixelPass input, PixelPass edges, EffectContext context)
        => this switch {
            Magnitude => Some<EffectResult>(input.Recolored(edges)),
            Lines { Width.IsNone: true, Fill.IsNone: true } => None,
            Lines lines => Some<EffectResult>(new EffectResult.Layer(new PixelPass.Filtered(edges, new ImageFilter.Lines(
                lines.Threshold, (float)lines.Width.Pixels(context.Extent), context.Encoded(lines.Line), context.Encoded(lines.Fill.IfNone(lines.Line)), lines.Fill.Map(static _ => 1f).IfNone(0f))))),
        };
}

[SmartEnum<string>]
public sealed partial class EdgeChannel {
    public static readonly EdgeChannel Luma = new("luma", static gamut => new EdgeSource.Luma(gamut));
    public static readonly EdgeChannel Color = new("color", static _ => new EdgeSource.Color());
    public static readonly EdgeChannel Hue = new("hue", static _ => new EdgeSource.Hue());
    public static readonly EdgeChannel Saturation = new("saturation", static _ => new EdgeSource.Saturation());
    public static readonly EdgeChannel Value = new("value", static _ => new EdgeSource.Value());
    public static readonly EdgeChannel Alpha = new("alpha", static _ => new EdgeSource.Alpha());

    [UseDelegateFromConstructor]
    public partial EdgeSource Plane(Gamut gamut);
}

public sealed record GeometryOutline(float Step = 0.05f, float Alignment = 0f) : IEffect<GeometryOutline> {
    public Angle CreaseAngle { get; init; } = Angle.FromDegrees(45.6m);
    public ContourStroke Outer { get; init; } = ContourStroke.Default;
    public ContourStroke Inner { get; init; } = ContourStroke.Default with { Width = ShortSideLength.Create(PixelExtent.Reference.Share(1.5d)) };
    public Option<LineClass> Silhouette { get; init; } = LineClass.Outer;
    public Option<LineClass> Crease { get; init; } = LineClass.Inner;
    public Option<LineClass> Object { get; init; } = LineClass.Outer;
    public Option<LineClass> Material { get; init; }
    public Option<OutlineTaper> Taper { get; init; }
    public Option<Unicolour> Paper { get; init; }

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

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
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
                select (EffectResult)new EffectResult.Layer(new PixelPass.Filtered(
                    input, new ImageFilter.Outlines(drawn.Depth, lines, Paper.Map(context.Encoded).IfNone(() => new SignalLight(Vector4.Zero, context.Signal.Encode))))))
            .As();
}

public sealed record ContourStroke {
    public ShortSideLength Width { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(3d));
    public Unicolour Color { get; init; } = new(ColourSpace.Rgb, 0d, 0d, 0d);
    public Option<UnitsNet.Length> World { get; init; }

    public static ContourStroke Default { get; } = new();
}

public sealed record OutlineTaper(UnitsNet.Length Near, [property: Range(1, int.MaxValue)] int Samples = 257) {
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
