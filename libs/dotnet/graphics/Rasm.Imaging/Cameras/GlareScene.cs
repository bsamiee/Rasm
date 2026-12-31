using System.ComponentModel.DataAnnotations;
using System.Drawing;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using UnitsNet;

namespace Rasm.Imaging.Cameras;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed partial record GlareAir {
    public bool Scatters => Seq(ExtinctionRed, ExtinctionGreen, ExtinctionBlue).Exists(static extinction => extinction > ReciprocalLength.Zero);
}

public sealed partial record GlareCause {
    public bool Dark
        => Kind switch {
            GlareHalo { Share: var share } => share == Vector3.Zero,
            GlareSoft { Share: var share } => share == Vector3.Zero,
            GlareFilm { Share: var share } => share == Vector3.Zero,
            GlareLobe { Share: var share } => share == Vector3.Zero,
            GlareEye => false,
            null => true,
        };
}

public sealed partial record GlareScene : IEffect<GlareScene>, IDomains<GlareScene> {
    public static Seq<DomainRule<GlareScene>> Domains { get; } = [DomainRule.Of(static (GlareScene state) => state.Opening, static _ => EffectFiles.Picture)];

    public static GlareScene Starburst { get; } = new() { Glare = Glare.Default, Causes = [], Star = Diffraction.Colorless with { Dispersion = 1f } };

    public static GlareScene Sparkle { get; } = new() {
        Glare = Glare.Default with { Highlights = 5f },
        Causes = [],
        Star = Diffraction.Colorless with { Dispersion = 1f, Iris = Iris.Needles with { Blades = 4, Rotation = Angle.FromDegrees(45) } },
        From = new Coverage(
            CoverageSource.Peaks.Default,
            new CoverageLayer(new CoverageSource.Scattered(new Scatter(ShortSideLength.Create(0.06f), ShortSideLength.Create(0.06f)) {
                Density = 0.8f, Life = NodaTime.Duration.FromSeconds(1.2d),
            })) {
                Response = ResponseCurve.Validated([new UnitPoint(Fraction.MinValue, Fraction.Clamped(0.4f)), new UnitPoint(Fraction.MaxValue, Fraction.MaxValue)]).ThrowIfFail(),
            }),
    };

    public static GlareScene WetLens { get; } = new() {
        Glare = Glare.Default with { Restraint = 1, Dirt = 8f },
        Soil = new CoverageSource.Scattered(new Scatter(ShortSideLength.Create(0.11f), ShortSideLength.Create(0.03f)) { Density = 0.75f, Sizes = Distribution.PerLevel(1f, 2) }, Softness: 0.35f),
    };

    public Option<Diffraction> Star { get; init; }
    public Option<string> Opening { get; init; }
    public Coverage From { get; init; } = Coverage.Whole;
    public Coverage Soil { get; init; } = CoverageSource.Soil.Default;

    [Range(0d, double.Tau, MinimumIsExclusive = true)]
    public Option<Angle> Field { get; init; }

    public static Seq<EffectLook<GlareScene>> Looks => [
        .. Presets.Map<EffectLook<GlareScene>>(static preset => preset),
        new("starburst", Starburst), new("sparkle", Sparkle), new("wet_lens", WetLens) { Caption = "Wet lens" },
    ];

    private bool Spreads => Strength > 0f && (Glare.Air.Scatters || Causes.Exists(static cause => !cause.Dark));
    private Option<Coverage> Soiled => Glare.Dirt is 0f || !Spreads ? None : Some(Soil);

    public bool Idle => Star.IsNone && !Spreads;

    public EffectNeeds Needs
        => new EffectNeeds { Images = Star.IsSome ? Opening.ToSeq() : [] } + From.Needs + Soiled.Map(static soil => soil.Needs).IfNone(EffectNeeds.None) + (Glare.Air.Scatters ? new() { OptionalGuides = [PlaneRole.Depth] } : EffectNeeds.None);

    public Option<EffectReach> Reach(EffectContext context)
        => from placed in From.Reach(context)
           from soiled in Soiled.Traverse(soil => soil.Reach(context)).As()
           from spikes in Star.Traverse(star => new PointSpread.Diffraction(star, context.Working).Reach(context.Canvas).ToOption()).As()
           from spread in Spreads ? Near(context) : new EffectReach(0)
           select (placed | soiled.IfNone(new EffectReach(0))) + new EffectReach(spikes.IfNone(0)) + spread;

    private Option<EffectReach> Near(EffectContext context)
        => from size in EffectContext.OverviewOf(context.Canvas).ToOption()
           from reads in context.Reads
           from reach in reads(new GlareFilter(this, Radian(context), context.Working) {
               Window = Some((context.Canvas, Point.Empty)), Halvings = EffectContext.Halvings(context.Canvas, size), Far = Some<Picture>(new Picture.Frame()),
           }).ToOption()
           select reach;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) {
        double radian = Radian(context);
        return from near in Lit(input, context, radian)
               from far in Spreads && context.Window.IsSome ? Afar(input, context, radian).Map(Some) : Option<(Picture Light, int Halvings)>.None
               from soil in Soiled.Traverse(held => held.Plane(input, context)).As()
               select Some<EffectResult>(context.Encoded(!Spreads ? near.Light : new Picture.Filtered(near.Light, near.Spread with {
                   Soil = soil.Flatten(),
                   Window = context.Window,
                   Far = far.Map(static held => held.Light),
                   Halvings = far.Map(static held => held.Halvings).IfNone(0),
               })));
    }

    private Fin<(Picture Light, int Halvings)> Afar(Picture input, EffectContext context, double radian)
        => from whole in context.Entire(input)
           from lit in Lit(whole.Input, whole.Context, radian)
           select ((Picture)new Picture.Filtered(lit.Light, lit.Spread with { Window = Some((context.Canvas, Point.Empty)), Halvings = whole.Halvings, Gathers = true }), whole.Halvings);

    private Fin<(Picture Light, GlareFilter Spread)> Lit(Picture input, EffectContext context, double radian)
        => from coverage in From.Plane(input, context)
           let light = context.Decoded(input)
           from opening in Opening.Filter(_ => Star.IsSome).Traverse(context.Image).As()
           from starred in Star.Traverse(star => Starred(new PointSpread.Diffraction(star, context.Working) { Opening = opening.Map(static frame => Picture.Of(frame)) }, light, coverage, context)).As()
           select (starred.IfNone(light), new GlareFilter(this, radian, context.Working) { From = coverage, Distance = Glare.Air.Scatters ? context.Guide(PlaneRole.Depth) : None });

    private Fin<Picture> Starred(PointSpread.Diffraction star, Picture light, Option<Picture> coverage, EffectContext context) {
        BrightPass bright = new(Glare.Threshold, Glare.Knee) { From = coverage };
        return star.Convolved(new Picture.Transformed(new Picture.Filtered(light, bright with { Highlights = Glare.Highlights }),
                new ColorTransform.Affine(Matrix4x4.CreateScale(context.Working.Linear(Glare.Tint).AsVector3()))), context.Canvas, WrapMode.TransparentBlack)
            .Map(Picture (spread) => new Picture.Filtered(light, new ImageFilter.Residual(new Picture.Filtered(light, bright), spread)));
    }

    private double Radian(EffectContext context)
        => context.Camera.Bind(static camera => camera.Rectilinear).Filter(_ => Field.IsNone).Map(flat => (double)context.Extent.Height / flat.Window.Size.Y)
            .IfNone(() => int.Max(context.Canvas.Width, context.Canvas.Height) / (double)Field.IfNone(Angle.FromDegrees(45)).Radians);
}

public sealed record GlareFilter(GlareScene Scene, double Radian, Gamut Working) : ImageFilter {
    public Option<Picture> From { get; init; }
    public Option<Picture> Distance { get; init; }
    public Option<Picture> Soil { get; init; }
    public Option<(PixelExtent Extent, Point Origin)> Window { get; init; }
    public Option<Picture> Far { get; init; }
    public int Halvings { get; init; }
    public bool Gathers { get; init; }
}

public sealed record BrightPass(float Threshold, float Knee) : ImageFilter {
    public float Highlights { get; init; }
    public Option<Picture> From { get; init; }
}
