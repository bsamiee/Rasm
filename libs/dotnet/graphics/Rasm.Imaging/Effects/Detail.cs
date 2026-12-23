using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Warping;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Editing.Values;
using UnitsNet;
using Wacton.Unicolour;

namespace Rasm.Imaging.Effects;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Denoise(DenoiseQuality Quality = DenoiseQuality.High) : IEffect<Denoise> {
    public DenoisePasses Guides { get; init; } = DenoisePasses.AlbedoNormal;
    public GuidePrefilter Prefilter { get; init; } = GuidePrefilter.Accurate;

    [Description("Denoiser memory budget in MiB. Leave unset to use the device default")]
    public Option<uint> MemoryBudgetMiB { get; init; }

    [Description("Largest image to filter before restoring fine detail. Leave unset to denoise at native resolution")]
    public Option<PixelExtent> Resolution { get; init; }

    public static Denoise Default { get; } = new(DenoiseQuality.Fast) {
        Prefilter = GuidePrefilter.Fast,
        Resolution = PixelExtent.Validated(PixelExtent.Reference.Width / 6, PixelExtent.Reference.Height / 6).ThrowIfFail(),
    };

    public EffectNeeds Needs => new() { OptionalGuides = Guides.Roles };

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context) {
        PixelExtent size = Resolution.Map(context.Extent.Fitted).IfNone(context.Extent);
        PixelPass Scaled(PixelPass plane) => size == context.Extent ? plane : new PixelPass.Filtered(plane, new ImageFilter.Scale(size, Sampling.Linear));
        PixelPass Filtered() {
            PixelPass source = Scaled(input);
            HashMap<GuideRole, PixelPass> found = context.Guides.Intersect(Guides.Roles);
            Option<DenoiseGuides> guides = found.Find(GuideRole.Albedo).Map(albedo =>
                Prefilter.Cleaned(new DenoiseGuides(Scaled(albedo), found.Find(GuideRole.Normal).Map(Scaled), Clean: false), Quality, MemoryBudgetMiB));
            PixelPass filtered = new PixelPass.Denoised(source, new DenoiseFilter.Beauty(guides) {
                InputScale = size == context.Extent ? 0f : float.Exp2((float)-context.Exposure),
            }, Quality) { MemoryBudgetMiB = MemoryBudgetMiB };
            return size == context.Extent ? filtered : new PixelPass.Filtered(input, new ImageFilter.Residual(source, filtered));
        }

        return context.Rendering ? Option<EffectResult>.None : Some<EffectResult>(Filtered());
    }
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
    public static readonly GuidePrefilter Off = new("off", static (guides, _, _) => guides with { Clean = true });
    public static readonly GuidePrefilter Fast = new("fast", static (guides, _, _) => guides);
    public static readonly GuidePrefilter Accurate = new("accurate", static (guides, quality, budget) => guides.Prefiltered(quality, budget));

    [UseDelegateFromConstructor]
    public partial DenoiseGuides Cleaned(DenoiseGuides guides, DenoiseQuality quality, Option<uint> memoryBudgetMiB = default);
}

public sealed record Clarity(float Highlights = 1f, float Shadows = 1f, float Detail = 1f) : IEffect<Clarity>, IDomains<Clarity> {
    public static Seq<DomainRule<Clarity>> Domains { get; } = [
        DomainRule.Of(static (Clarity state) => state.Detail, static _ => Scale.Free with { Usual = Some((0.2d, 2d)) }),
    ];

    public ShortSideLength Cell { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(64d));
    public ShortSideLength Surround { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(160d));
    [Range(0d, 1d)]
    public float BaseMix { get; init; } = 0.6f;

    public static Clarity Default { get; } = new(1.04f, 0.97f, 1.18f);

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => this switch {
            { Highlights: 1f, Shadows: 1f, Detail: 1f } => Option<EffectResult>.None,
            _ => Some<EffectResult>(new PixelPass.Filtered(
                input, new ImageFilter.LocalTone(Highlights, Shadows, Detail, Cell.Pixels(context.Extent), Surround.Pixels(context.Extent), context.Working, BaseMix))),
        };
}

public sealed record Sharpen(float Sharpness = 0.5f) : IEffect<Sharpen>, IDomains<Sharpen> {
    public static Seq<DomainRule<Sharpen>> Domains { get; } = [
        DomainRule.Of(static (Sharpen state) => state.Sharpness, static _ => Scale.Free.Within(0d, 8d) with { Usual = Some((0d, 2d)) }),
    ];

    public static Sharpen Default { get; } = new();

    public ShortSideLength Radius { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(1d));

    [Description("Exposure-adjusted luminance contrast above which sharpening starts to ease")]
    public float Onset { get; init; } = 0.2f;

    [Description("Exposure-adjusted luminance contrast at which sharpening stops")]
    public float Ceiling { get; init; } = 0.85f;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context) {
        float exposure = float.Exp2((float)-context.Exposure);
        return Sharpness is 0f || (float)Radius is 0f
            ? Option<EffectResult>.None
            : Some<EffectResult>(new PixelPass.Filtered(input, new ImageFilter.AdaptiveSharpen(
                Sharpness, (float)Radius.Pixels(context.Extent), Onset * exposure, Ceiling * exposure, context.Working)));
    }
}

public closed record Painterly : IEffect<Painterly>, IDomains<Painterly> {
    public sealed record Classic : Painterly {
        [Description("Integrate fractional borders of the brush footprint")]
        public bool Fractional { get; init; }
    }

    public sealed record Anisotropic(float Sharpness = 8f, float Eccentricity = 1f) : Painterly {
        public ShortSideLength Uniformity { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(10d));

        [Description("Relief of brush strokes drawn along the flow of the picture, in stops of reflected light")]
        [Range(0d, 4d)]
        public float Impasto { get; init; } = 0.5f;
    }

    public static Seq<DomainRule<Painterly>> Domains { get; } = [
        DomainRule.Of(static (Painterly state) => state.Size.Value, static _ => Scale.Free with { Usual = Some((0.004d, 0.035d)) }),
    ];

    public Varying<ShortSideLength> Size { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(14d));

    [Description("Share of the original edge kept between strokes")]
    [Range(0d, 1d)]
    public float StrokeHold { get; init; }

    [Description("Edge strength over which stroke hold rises")]
    public LevelRange EdgeBand { get; init; } = new(0.015f, 0.15f);

    [Description("Canvas relief in stops of reflected light")]
    [Range(0d, 1d)]
    public float CanvasRelief { get; init; }

    public ShortSideLength CanvasPitch { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(8d));

    public CanvasWeave Weave { get; init; } = new();

    public static Painterly Default { get; } = new Anisotropic();

    public static Seq<EffectLook<Painterly>> Looks { get; } = [
        new(nameof(Anisotropic), Default),
        new(nameof(Classic), new Classic()),
        new("Canvas", Default with { StrokeHold = 0.25f, CanvasRelief = 0.12f }),
    ];

    public EffectNeeds Needs => Size.Needs;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => from radius in context.Varied(input, Size)
           from finish in this is { StrokeHold: 0f, CanvasRelief: 0f }
               ? Option<KuwaharaFinish>.None
               : KuwaharaFinish.Validated(StrokeHold, EdgeBand, CanvasRelief, (float)CanvasPitch.Pixels(context.Extent), Weave).Map(Some)
           from pass in this switch {
               Classic classic => Kuwahara.Quadrants(input, radius, finish, classic.Fractional),
               Anisotropic brush => Kuwahara.Sectors(input, radius, brush.Uniformity.Pixels(context.Extent) / 3d, brush.Sharpness, brush.Eccentricity, brush.Impasto, finish),
           }
           select ReferenceEquals(pass, input) ? Option<EffectResult>.None : Some<EffectResult>(pass);
}

public sealed record EdgeDetect : IEffect<EdgeDetect> {
    public EdgeOperator Operator { get; init; } = EdgeOperator.Canny;
    public EdgeChannel Source { get; init; } = EdgeChannel.Luma;
    public EdgeRendering Rendering { get; init; } = new EdgeRendering.Lines { Fill = new Unicolour(ColourSpace.Rgb, 0d, 0d, 0d) };
    public Option<ShortSideLength> Softening { get; init; }
    [Range(0d, 1d)]
    public float LowThreshold { get; init; } = new ImageFilter.Canny().Low;
    [Range(0d, 1d)]
    public float HighThreshold { get; init; } = new ImageFilter.Canny().High;
    public Option<int> HysteresisPasses { get; init; }
    public bool Perceptual { get; init; }

    public static EdgeDetect Default { get; } = new();

    public EffectNeeds Needs
        => Rendering is EdgeRendering.Lines lines
            ? lines.Width.Filter(static width => (float)width.Value > 0f).Map(static width => width.Needs).IfNone(EffectNeeds.None)
            : EffectNeeds.None;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => Rendering switch {
            EdgeRendering.Magnitude => Some<EffectResult>(input.Recolored(Detected(input, context))),
            EdgeRendering.Lines lines when lines.Fill.IsNone && lines.Width.ForAll(static width => (float)width.Value is 0f) => Option<EffectResult>.None,
            EdgeRendering.Lines lines =>
                from width in lines.Width.Traverse(value => context.Varied(input, value)).As()
                let ink = context.Encoded(lines.Line)
                let fill = lines.Fill.Map(context.Encoded)
                from tone in lines.Toned(input, context, fill, ink, Softening)
                let strength = Operator == EdgeOperator.Canny && lines.WidthByStrength > 0f
                    ? Some(EdgeOperator.Sobel.Detected(input, Source.Plane(context.Working), Softening.Pixels(context.Extent)))
                    : None
                select Some<EffectResult>(new EffectResult.Layer(new PixelPass.Filtered(
                    Detected(input, context),
                    new ImageFilter.Lines(lines.Threshold, width.IfNone(static () => new VaryingNumber(0f)), ink, fill.IfNone(ink),
                        fill.IsSome ? 1f : 0f, lines.WidthByStrength, strength) { Underlay = tone }))),
        };

    private PixelPass Detected(PixelPass input, EffectContext context)
        => Operator.Detected(input, Source.Plane(context.Working), Softening.Pixels(context.Extent),
            new ImageFilter.Canny(LowThreshold, HighThreshold, Softening.Map(size => (float)size.Pixels(context.Extent)), HysteresisPasses, Perceptual));
}

public closed record EdgeRendering {
    public sealed record Magnitude : EdgeRendering;

    public sealed record Lines(float Threshold = 0.1f) : EdgeRendering, IDomains<Lines> {
        public static Seq<DomainRule<Lines>> Domains { get; } = [
            DomainRule.Of(static (Lines state) => state.Threshold, static _ => Scale.Free with { Usual = Some((0.02d, 0.5d)) }),
        ];

        public Unicolour Line { get; init; } = new(ColourSpace.Rgb, 1d, 1d, 1d);
        public Option<Unicolour> Fill { get; init; }
        [Description("How far image luminance blends the fill toward the line color")]
        [Range(0d, 1d)]
        public float ToneStrength { get; init; }
        [Description("Gaussian sigma for the fill tone. Leave unset to follow edge softening")]
        public Option<ShortSideLength> ToneSoftening { get; init; }
        [Range(0d, 1d)]
        public float WidthByStrength { get; init; }
        public Option<Varying<ShortSideLength>> Width { get; init; } = Some<Varying<ShortSideLength>>(ShortSideLength.Create(PixelExtent.Reference.Share(1d)));

        internal Fin<Option<PixelPass>> Toned(PixelPass input, EffectContext context, Option<SignalLight> fill, SignalLight ink, Option<ShortSideLength> softening)
            => ToneStrength is 0f || fill.IsNone ? Option<PixelPass>.None
                : Fault.Unless(ToneStrength is >= 0f and <= 1f, ImagingReason.Range, ToneStrength).Map(_ => fill.Map<PixelPass>(paper => {
                    PixelPass luminance = new PixelPass.Positional(new PixelPass.Point(input.Straight, context.Signal.Decode),
                        new PositionalOperation.EdgeSource(new EdgeSource.Luma(context.Working)));
                    PixelPass bounded = new PixelPass.Point(luminance, new ColorTransform.Range(Some((0f, 0f)), Some((1f, 1f))));
                    double sigma = (ToneSoftening || softening).Pixels(context.Extent);
                    PixelPass field = sigma is 0d ? bounded : new PixelPass.Filtered(bounded, new ImageFilter.Gaussian(sigma, WrapMode.Mirror));
                    Vector3 start = paper.Linear.AsVector3();
                    Vector3 span = ToneStrength * (ink.Linear.AsVector3() - start);
                    return new PixelPass.Point(field, ColorTransform.Of([
                        new ColorTransform.Affine(Gamut.Columns(rgb => rgb.X * span) with { Translation = start }), paper.Encoding,
                    ]));
                }));
    }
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

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context) {
        Seq<(OutlineSource Source, LineClass Line)> sources = Sources.Strict();
        return sources.IsEmpty && Paper.IsNone ? Option<EffectResult>.None :
            from depth in context.Required(GuideRole.Depth)
            from marks in sources.Traverse(item =>
                from guide in item.Source.Role == GuideRole.Depth ? depth : context.Required(item.Source.Role)
                from mark in Marks(item.Source, context).ToFin(Fault.Of(ImagingReason.Missing, nameof(context.Camera)))
                select (item.Line, Mark: (mark, guide))).As()
            from taper in Taper.Filter(_ => !sources.IsEmpty).Traverse(held =>
                PixelPass.Table([.. Fraction.Partition(held.Samples).Map(at => new Vector4(new Vector3((float)held.Profile.At(at)), 1f))])
                    .Map(table => (held.Near.Meters.ToDouble(), table))).As()
            from lines in toSeq(LineClass.Items)
                .Map(line => (Style: Drawn(line), Sources: marks.Filter(source => source.Line == line).Map(static source => source.Mark).Strict()))
                .Filter(static line => !line.Sources.IsEmpty)
                .Traverse(line =>
                    from pixels in context.Varied(input, line.Style.Stroke.Width)
                    from width in ContourWidth.Of(pixels, line.Style.Stroke.World.Map(static world => world.Meters.ToDouble()), context.Camera, taper)
                    select new ContourLine(line.Sources, line.Style.Alignment, width, context.Encoded(line.Style.Stroke.Color)) {
                        Wobble = (float)line.Style.Stroke.Wobble.Pixels(context.Extent), Breaks = line.Style.Stroke.Breaks,
                        Spacing = (float)line.Style.Stroke.Spacing.Pixels(context.Extent), Seed = line.Style.Stroke.Seed,
                    })
                .As()
            select Some<EffectResult>(new EffectResult.Layer(new PixelPass.Filtered(
                input, new ImageFilter.Outlines(depth, lines, Paper.Map(context.Encoded).IfNone(() => new SignalLight(Vector4.Zero, context.Signal.Encode))))));
    }
}

public sealed record ContourStroke {
    public Varying<ShortSideLength> Width { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(3d));
    public Unicolour Color { get; init; } = new(ColourSpace.Rgb, 0d, 0d, 0d);
    public Option<UnitsNet.Length> World { get; init; }

    [Description("Maximum drift of the centerline")]
    public ShortSideLength Wobble { get; init; } = ShortSideLength.Create(0f);

    [Description("Threshold for leaving gaps in the stroke")]
    [Range(0d, 1d)]
    public float Breaks { get; init; }

    [Description("Length over which the centerline drifts or breaks")]
    public ShortSideLength Spacing { get; init; } = ShortSideLength.Create(0.018f);

    public int Seed { get; init; }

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
