using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using UnitsNet;

namespace Rasm.Imaging.Cameras;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed partial record LensPupil {
    [Description("Farthest light lands from the middle of a blur, over its radius")]
    public double Reach => CameraTypes.lens_reach(new Lens_pupil {
        iris = new metal_iris_parameters { squeeze = Iris.Squeeze, circumradius = Iris.Circumradius }, coma = Coma, astigmatism = Astigmatism,
    });
}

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
    public static Defocus Portrait { get; } = new Depth { Radius = ShortSideLength.Create(0.018f), Pupil = LensPupil.Round with { Barrel = 0.4f }, Highlights = 1.5f };
    public static Defocus Miniature { get; } = new Tilt();
    public static Defocus Swirling { get; } = new Curvature { Pupil = LensPupil.Round with { Barrel = 0.55f, Swirl = Angle.FromDegrees(45) }, Highlights = 2f };

    public Varying<ShortSideLength> Radius { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Across(0.02f));
    [Description("Opening of the lens and the errors that shape its blur")]
    public LensPupil Pupil { get; init; } = LensPupil.Round;
    [Description("What the glass takes from the light on its way through the opening")]
    public LensGlass Glass { get; init; } = LensGlass.Default;
    [Description("Stops by which clipped white was brighter than the picture holds")]
    [Range(0d, 12d), Usual(0d, 4d)] public float Highlights { get; init; }

    public bool Idle => (float)Radius.Value is 0f || Pupil.Iris.Obstruction is 1f;

    public EffectNeeds Needs => this is Depth ? new EffectNeeds { Guides = [PlaneRole.Depth] } + Radius.Needs : Radius.Needs;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) {
        ImageFilter.Defocused lens = new(Pupil, 0d) { Glass = Glass, Highlights = Highlights };
        return from radius in context.Varied(input, Radius)
               from blurred in this switch {
                   Uniform => Some(input.Through(lens, radius)),
                   Depth depth => from guide in context.Required(PlaneRole.Depth)
                                  from camera in context.View
                                  from gathered in Bokeh.Depth(input, guide, lens, camera, radius, depth.FocusDistance, depth.Lens, depth.FocusNormal)
                                  select gathered,
                   Curvature curvature => Focal(radius, curvature.Placement, curvature.Extent, curvature.Feather, curvature.Aspect, 2),
                   Tilt tilt => Focal(radius, tilt.Placement, tilt.Extent, tilt.Feather, 0f, 1),
               }
               select blurred.Map(static EffectResult (pass) => pass);

        Fin<Option<Picture>> Focal(VaryingNumber radius, FieldPlacement placement, ShortSideLength extent, ShortSideLength feather, float aspect, int power)
            => from valid in Fault.Unless(aspect is >= 0f and < float.PositiveInfinity && (float)feather is > 0f and < float.PositiveInfinity, ImagingReason.Range, (aspect, feather))
               from region in aspect switch {
                   > 0f => ShapePrimitive.Default.Sized(new Vector2(extent * aspect, extent)),
                   _ => DistanceField.Shape.Box(new Vector2(float.PositiveInfinity, extent)),
               }
               from distance in region.Drawn(placement, context.Canvas)
               let blurred = context.Drawn(distance.Through(FieldAnswer.Curved(share => float.Pow(share, power), feather)))
               select Some(input.Through(lens, radius, share => share.Match(
                   Some: held => blurred.Times(new Picture.Filtered(held, new ImageFilter.Scale(context.Extent, Sampling.Linear))), None: () => blurred)));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Bokeh {
    [Description("A picture through a lens whose blur a share holds back, unchanged where nothing blurs")]
    internal static Picture Through(this Picture input, ImageFilter.Defocused lens, VaryingNumber radius, Func<Option<Picture>, Option<Picture>>? shared = null, double headroom = 1d) {
        float widest = radius.Magnitude;
        Option<Picture> share = radius.IsVarying
            ? radius.Coverage.Map(Picture (coverage) => new Picture.Point(
                coverage.Opaque, new ColorTransform.Range(Some((0f, radius.Least * radius.Value / widest)), Some((1f, radius.Value / widest)))))
            : None;
        return widest is 0f || lens.Pupil.Iris.Obstruction is 1f
            ? input : new Picture.Filtered(input, lens with { Radius = headroom * widest, Share = shared is null ? share : shared(share) });
    }

    internal static Fin<Option<Picture>> Depth(
        Picture input, Picture depth, ImageFilter.Defocused lens, Camera camera, VaryingNumber radius,
        Option<UnitsNet.Length> focusDistance = default, Option<LensFocus> optics = default, Option<Vector3> focusNormal = default) {
        double reach = radius.Magnitude;
        return from validFocus in Fault.Unless(focusDistance.ForAll(static d => d > UnitsNet.Length.Zero && double.IsFinite((double)d.Meters)), ImagingReason.Range, focusDistance)
               from optical in optics.Traverse(Optical).As()
               from stated in (focusDistance || camera.Focus.Map(static held => held.Distance)).Filter(_ => optical.IsNone && reach is not 0d)
                   .Traverse(focus => LensFocus.Blurring(camera.Lens, focus, reach / camera.Lens.Extent.Height)).As()
               select (optical.Map(static focus => (Focus: focus, Headroom: 1d)) || stated.Map(static focus => (Focus: focus, Headroom: 1.5d))).Map(resolved => input.Through(lens with {
                   Depth = Some(depth),
                   Lens = Some((focusNormal.Fold(resolved.Focus, static (focus, normal) => focus.Facing(normal)).On(camera.Lens), camera.Lens)),
               }, radius, headroom: resolved.Headroom));

        Fin<LensFocus> Optical(LensFocus optical)
            => from projection in camera.Rectilinear.ToFin(Fault.Of(ImagingReason.Unsupported, camera.Lens))
               from focus in focusDistance.Fold(optical, static (held, distance) => held with { Distance = distance }).Focusing
               select focus;
    }
}
