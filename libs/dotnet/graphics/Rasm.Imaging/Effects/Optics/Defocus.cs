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

        [Description("Camera-space normal of the plane through the focus distance")]
        public Option<Vector3> FocusNormal { get; init; }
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

    public bool Idle => (float)Radius.Value is 0f || Aperture.Obstruction is 1d;

    public EffectNeeds Needs => this is Depth ? new EffectNeeds { Guides = [GuideRole.Depth] } + Radius.Needs : Radius.Needs;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context) {
        BokehShape shape = new(Aperture, Fringe, CatEye, (float)Swirl.Radians, Highlights);
        return from radius in context.Varied(input, Radius)
               from blurred in this switch {
                   Uniform => Bokeh.Uniform(input, context.Extent, shape, radius, WrapMode.Clamp).Map(static pass => Some(pass)),
                   Depth depth => from guide in context.Required(GuideRole.Depth)
                                  from camera in context.View
                                  from gathered in Bokeh.Depth(input, guide, shape, camera, radius, depth.FocusDistance, depth.Lens, depth.FocusNormal)
                                  select gathered,
                   Curvature curvature => Focal(radius, curvature.Placement, curvature.Extent, curvature.Feather, curvature.Aspect, 2),
                   Tilt tilt => Focal(radius, tilt.Placement, tilt.Extent, tilt.Feather, 0f, 1),
               }
               select blurred.Map(static EffectResult (pass) => pass);

        Fin<Option<PixelPass>> Focal(VaryingNumber radius, FieldPlacement placement, ShortSideLength extent, ShortSideLength feather, float aspect, int power)
            => from valid in Fault.Unless(aspect is >= 0f and < float.PositiveInfinity && (float)feather > 0f, ImagingReason.Range, (aspect, feather))
               from region in aspect switch {
                   > 0f => DistanceField.Ellipse.Validated(new Vector2(extent * aspect, extent), 2f).Map(static DistanceField (ellipse) => ellipse),
                   _ => new DistanceField.Box(new Vector2(float.PositiveInfinity, extent), 0f),
               }
               from focal in Bokeh.Focal(input, shape, context.Extent, region, placement.Frame(context.Extent), feather, power, radius)
               select Some(focal);
    }
}
