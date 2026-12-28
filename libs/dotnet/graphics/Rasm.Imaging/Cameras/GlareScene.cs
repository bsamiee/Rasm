using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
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
    [Description("Whether anything lies between the scene and the lens")]
    public bool Scatters => Seq(ExtinctionRed, ExtinctionGreen, ExtinctionBlue).Exists(static extinction => extinction > ReciprocalLength.Zero);
}

public sealed partial record GlareCause {
    [Description("Whether it takes no light from where it was headed")]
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

[Description("Light that leaves where it was headed and lands around it, in the air, at the blades and on the glass of the lens, in the film and in the eye")]
public sealed partial record GlareScene : IEffect<GlareScene> {
    public static GlareScene Starburst { get; } = new() { Glare = Glare.Default, Causes = [], Star = Diffraction.Colorless with { Dispersion = 1f } };

    public static GlareScene Sparkle { get; } = new() {
        Glare = Glare.Default,
        Causes = [],
        Star = Diffraction.Colorless with { Dispersion = 1f, Iris = Iris.Needles with { Blades = 4, Rotation = Angle.FromDegrees(45) } },
        Highlights = 5f,
        From = new Coverage(
            CoverageSource.Peaks.Default,
            new CoverageLayer(new CoverageSource.Scattered(new Scatter(ShortSideLength.Create(0.06f), ShortSideLength.Create(0.06f)) {
                Density = 0.8f, Life = NodaTime.Duration.FromSeconds(1.2d),
            })) {
                Response = ResponseCurve.Validated([new UnitPoint(Fraction.MinValue, Fraction.Clamped(0.4f)), new UnitPoint(Fraction.MaxValue, Fraction.MaxValue)]).ThrowIfFail(),
            }),
    };

    public static Seq<EffectLook<GlareScene>> Looks
        => Presets.Map(static preset => new EffectLook<GlareScene>(preset.Key, preset.Value) { Caption = preset.Title })
            + Seq(new EffectLook<GlareScene>("starburst", Starburst), new EffectLook<GlareScene>("sparkle", Sparkle));

    [Description("Star a light becomes as it bends around the blades of the opening and what stands in it")] public Option<Diffraction> Star { get; init; }
    [Description("Where a picture sheds light")] public Coverage From { get; init; } = Coverage.Whole;
    [Description("Stops by which clipped white was brighter than the picture holds")][Range(0d, 12d), Usual(0d, 4d)] public float Highlights { get; init; }
    [Description("Where dirt lies on the front of the lens, which lights up by the factor of the glare")] public Coverage Soil { get; init; } = new CoverageSource.Soil(ShortSideLength.Create(0.09f));
    [Description("Angle the greater side of the picture spans, by which the air and the eye scatter. That of the camera where none is stated, or 45 degrees")]
    public Option<Angle> Field { get; init; }

    private bool Spreads => Glare.Air.Scatters || Causes.Exists(static cause => !cause.Dark);

    public bool Idle => Star.IsNone && !Spreads;

    public EffectNeeds Needs
        => From.Needs + (Glare.Dirt is 0f ? EffectNeeds.None : Soil.Needs) + (Glare.Air.Scatters ? new() { OptionalGuides = [PlaneRole.Depth] } : EffectNeeds.None);

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => from seen in Fault.Unless(Field.ForAll(static angle => angle > Angle.Zero), ImagingReason.Range, Field)
           from coverage in From.Plane(input, context)
           from soil in Glare.Dirt is 0f ? Option<Picture>.None : Soil.Plane(input, context)
           let light = context.Decoded(input)
           from starred in Star.Traverse(star => Starred(star, light, coverage, context)).As()
           let lit = starred.IfNone(light)
           select Some<EffectResult>(context.Encoded(!Spreads ? lit : new Picture.Filtered(lit, new ImageFilter.Glare(this, Radian(context), context.Working) {
               From = coverage, Soil = soil, Distance = Glare.Air.Scatters ? context.Guide(PlaneRole.Depth) : None,
           })));

    private Fin<Picture> Starred(Diffraction star, Picture light, Option<Picture> coverage, EffectContext context) {
        Picture bright = new Picture.Filtered(light, new ImageFilter.BrightPass(Glare.Threshold, Glare.Knee) { From = coverage });
        Vector3 gain = float.Exp2(Highlights) * context.Working.Linear(Glare.Tint).AsVector3();
        return new PointSpread.Diffraction(star.Iris, star.Radius * context.Canvas.ShortSide, context.Working, star.Dispersion) { Glass = star.Glass }
            .Convolved(new Picture.Point(bright, new ColorTransform.Affine(Matrix4x4.CreateScale(gain))), context.Extent, WrapMode.Black)
            .Map(Picture (spread) => new Picture.Filtered(light, new ImageFilter.Residual(bright, spread)));
    }

    [Description("Pixels of the picture for each radian in its middle")]
    private double Radian(EffectContext context)
        => context.Camera.Bind(static camera => camera.Rectilinear).Filter(_ => Field.IsNone).Map(flat => (double)context.Canvas.Height / flat.Window.Size.Y)
            .IfNone(() => int.Max(context.Canvas.Width, context.Canvas.Height) / (double)Field.IfNone(Angle.FromDegrees(45)).Radians);
}
