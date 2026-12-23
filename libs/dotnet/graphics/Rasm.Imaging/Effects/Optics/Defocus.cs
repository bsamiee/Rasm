using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using UnitsNet;

namespace Rasm.Imaging.Effects.Optics;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record Defocus : IEffect<Defocus>, IDomains<Defocus> {
    public sealed record Uniform : Defocus;

    public sealed record Depth : Defocus {
        [Description("Focus distance. When unset, uses the selected lens or camera focus")]
        public Option<UnitsNet.Length> FocusDistance { get; init; }

        [Description("Optical thin-lens override; leaves direct blur radius in place when unset")]
        public Option<LensFocus> Lens { get; init; }
    }

    public sealed record Curvature(
        [property: Description("Width over height of its sharp area, 0 for a band")][property: Range(0d, double.PositiveInfinity)] float Aspect = 1f) : Defocus {
        public FieldPlacement Placement { get; init; } = FieldPlacement.Default;
        public ShortSideLength Extent { get; init; } = ShortSideLength.Create(0.15f);
        public ShortSideLength Feather { get; init; } = ShortSideLength.Create(0.25f);
    }

    public sealed record Tilt : Defocus {
        public FieldPlacement Placement { get; init; } = FieldPlacement.Default;
        public ShortSideLength Extent { get; init; } = ShortSideLength.Create(0.15f);
        public ShortSideLength Feather { get; init; } = ShortSideLength.Create(0.25f);
    }

    public static Seq<DomainRule<Defocus>> Domains { get; } = [
        DomainRule.Of(static (Defocus state) => state.Radius.Value, static _ => Scale.Free.Within(0d, 0.25d) with { Usual = Some((0d, 0.05d)) }),
    ];

    public static Defocus Default { get; } = new Uniform { Radius = ShortSideLength.Create(0.006f) };
    public static Defocus Portrait { get; } = new Depth { Radius = ShortSideLength.Create(0.018f), CatEye = 0.4f, Highlights = 1.5f };
    public static Defocus Miniature { get; } = new Tilt();
    public static Defocus Swirling { get; } = new Curvature { CatEye = 0.55f, Swirl = Angle.FromDegrees(45), Highlights = 2f };

    public Varying<ShortSideLength> Radius { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Across(0.02f));
    public Iris Aperture { get; init; } = Iris.Create(6, double.Pi / 3d, 1d, 0d, 1d);
    public float Fringe { get; init; }
    [Description("Fraction of the pupil clipped at a corner")]
    [Range(0d, 1d)] public float CatEye { get; init; }
    [Description("Rotation of the aperture at a corner")] public Angle Swirl { get; init; }
    [Description("Extra weight of white highlights in stops")]
    [Range(0d, 16d)] public float Highlights { get; init; }

    public EffectNeeds Needs
        => (float)Radius.Value is 0f
            ? EffectNeeds.None
            : (this is Depth ? new EffectNeeds { Guides = [GuideRole.Depth] } : EffectNeeds.None) + Radius.Needs;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => (float)Radius.Value is 0f ? Option<EffectResult>.None : context.Varied(input, Radius).Bind(radius => this switch {
            Uniform => Blurred(input, context.Extent, Aperture, Fringe, radius, None, CatEye, (float)Swirl.Radians, Highlights),
            Depth depth => from guide in context.Required(GuideRole.Depth)
                           from camera in context.View
                           from gathered in Bokeh.Depth(input, guide, Aperture, Fringe, camera, radius, depth.FocusDistance, depth.Lens, CatEye, (float)Swirl.Radians, Highlights)
                           select gathered.Map(static EffectResult (pass) => pass),
            Curvature curvature => Focal(input, context.Extent, curvature.Placement, curvature.Extent, curvature.Feather, curvature.Aspect, 2, radius),
            Tilt tilt => Focal(input, context.Extent, tilt.Placement, tilt.Extent, tilt.Feather, 0f, 1, radius),
        });

    internal static Fin<Option<EffectResult>> Blurred(
        PixelPass input, PixelExtent extent, Iris iris, double fringe, VaryingNumber radius, Option<Vector4> channels, float catEye = 0f, float swirl = 0f, float highlights = 0f)
        => iris.Obstruction is 1d ? Option<EffectResult>.None
            : Bokeh.Uniform(input, extent, iris, fringe, radius, WrapMode.Clamp, channels, catEye, swirl, highlights).Map(static pass => Some<EffectResult>(pass));

    private Fin<Option<EffectResult>> Focal(
        PixelPass input, PixelExtent frame, FieldPlacement placement, ShortSideLength extent, ShortSideLength feather, float aspect, int power, VaryingNumber radius)
        => from valid in Fault.Unless(aspect is >= 0f and < float.PositiveInfinity && (float)feather > 0f, ImagingReason.Range, (aspect, feather))
           from region in aspect switch {
               > 0f => DistanceField.Ellipse.Validated(new Vector2(extent * aspect, extent), 2f).Map(static DistanceField (ellipse) => ellipse),
               _ => new DistanceField.Box(new Vector2(float.PositiveInfinity, extent), 0f),
           }
           from focal in Bokeh.Focal(input, Aperture, Fringe, frame, region, placement.Frame(frame), feather, power, radius, CatEye, (float)Swirl.Radians, Highlights)
           select Some<EffectResult>(focal);
}
