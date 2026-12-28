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
using UnitsNet;

namespace Rasm.Imaging.Cameras;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record BokehShape(Iris Iris, double Fringe = 0d, float CatEye = 0f, float Swirl = 0f, float Highlights = 0f) {
    internal Fin<Unit> Valid
        => Fault.Unless(float.IsFinite((float)Fringe) && CatEye is >= 0f and <= 1f && float.IsFinite(Swirl) && Highlights >= 0f && float.IsFinite(float.Exp2(Highlights)),
            ImagingReason.Range, (Fringe, CatEye, Swirl, Highlights));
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
    public static Defocus Portrait { get; } = new Depth { Radius = ShortSideLength.Create(0.018f), CatEye = 0.4f, Highlights = 1.5f };
    public static Defocus Miniature { get; } = new Tilt();
    public static Defocus Swirling { get; } = new Curvature { CatEye = 0.55f, Swirl = Angle.FromDegrees(45), Highlights = 2f };

    public Varying<ShortSideLength> Radius { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Across(0.02f));
    public Iris Aperture { get; init; } = Iris.Round;
    public float Fringe { get; init; }
    [Description("Fraction of the pupil clipped at a corner")]
    [Range(0d, 1d)] public float CatEye { get; init; }
    [Description("Rotation of the aperture at a corner")] public Angle Swirl { get; init; }
    [Description("Extra weight of white highlights in stops")]
    [Range(0d, 16d)] public float Highlights { get; init; }

    public bool Idle => (float)Radius.Value is 0f || Aperture.Obstruction is 1f;

    public EffectNeeds Needs => this is Depth ? new EffectNeeds { Guides = [PlaneRole.Depth] } + Radius.Needs : Radius.Needs;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) {
        BokehShape shape = new(Aperture, Fringe, CatEye, (float)Swirl.Radians, Highlights);
        return from radius in context.Varied(input, Radius)
               from blurred in this switch {
                   Uniform => Bokeh.Uniform(input, context.Extent, shape, radius, WrapMode.Clamp).Map(static pass => Some(pass)),
                   Depth depth => from guide in context.Required(PlaneRole.Depth)
                                  from camera in context.View
                                  from gathered in Bokeh.Depth(input, guide, shape, camera, radius, depth.FocusDistance, depth.Lens, depth.FocusNormal)
                                  select gathered,
                   Curvature curvature => Focal(radius, curvature.Placement, curvature.Extent, curvature.Feather, curvature.Aspect, 2),
                   Tilt tilt => Focal(radius, tilt.Placement, tilt.Extent, tilt.Feather, 0f, 1),
               }
               select blurred.Map(static EffectResult (pass) => pass);

        Fin<Option<Picture>> Focal(VaryingNumber radius, FieldPlacement placement, ShortSideLength extent, ShortSideLength feather, float aspect, int power)
            => from valid in Fault.Unless(aspect is >= 0f and < float.PositiveInfinity && (float)feather > 0f, ImagingReason.Range, (aspect, feather))
               from region in aspect switch {
                   > 0f => ShapePrimitive.Default.Sized(new Vector2(extent * aspect, extent)),
                   _ => DistanceField.Shape.Box(new Vector2(float.PositiveInfinity, extent)),
               }
               from focal in Bokeh.Focal(input, shape, context.Extent, region, context.Frame(placement), feather, power, radius)
               select Some(focal);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Bokeh {
    internal static Fin<Picture> Uniform(Picture input, PixelExtent extent, BokehShape shape, VaryingNumber radius, WrapMode border, Option<Vector4> channels = default)
        => radius.Coverage.Match(
                Some: coverage => Varied(coverage, extent, radius.Least, radius.Value),
                None: () => Picture.Table([new Vector4(new Vector3(radius.Value), 1f)])
                    .Map(Picture (plane) => new Picture.Filtered(plane, new ImageFilter.Scale(extent, Sampling.Linear))))
            .Bind(radii => Gathered(input, shape, radii, radius.Magnitude, gather => gather with { ChannelScale = channels, Border = border }));

    internal static Fin<Option<Picture>> Depth(
        Picture input, Picture depth, BokehShape shape, Camera camera, VaryingNumber radius,
        Option<UnitsNet.Length> focusDistance = default, Option<LensFocus> lens = default, Option<Vector3> focusNormal = default) {
        double reach = radius.Magnitude;
        return from valid in shape.Valid
               from validFocus in Fault.Unless(focusDistance.ForAll(static d => d > UnitsNet.Length.Zero && double.IsFinite((double)d.Meters)), ImagingReason.Range, focusDistance)
               from optical in lens.Traverse(Optical).As()
               from stated in (focusDistance || camera.Focus.Map(static held => held.Distance)).Filter(_ => optical.IsNone && reach is not 0d)
                   .Traverse(focus => LensFocus.Blurring(camera.Lens, focus, reach / camera.Lens.Extent.Height)).As()
               let scale = radius with { Value = reach is 0d ? 0f : (float)(radius.Value / reach) }
               from pass in (optical.Map(focus => (Focus: focus, Cap: reach)) || stated.Map(focus => (Focus: focus, Cap: 1.5d * reach)))
                   .Traverse(resolved => Gathered(input, shape,
                       new Picture.Positional(depth, new PositionalOperation.BokehDepth(
                           focusNormal.Fold(resolved.Focus, static (focus, normal) => focus.Facing(normal)), camera.Lens, resolved.Cap, scale)),
                       resolved.Cap, gather => gather with { Smoothing = double.Min(resolved.Cap / 6d, 2.5d), Depth = Some(depth) })).As()
               select pass;

        Fin<LensFocus> Optical(LensFocus optical)
            => from projection in camera.Rectilinear.ToFin(Fault.Of(ImagingReason.Unsupported, camera.Lens))
               from focus in focusDistance.Fold(optical, static (held, distance) => held with { Distance = distance }).Focusing
               select focus;
    }

    internal static Fin<Picture> Focal(
        Picture input, BokehShape shape, PixelExtent extent, DistanceField region, Matrix3x2 frame, float feather, int power, VaryingNumber cap)
        => from falloff in Fault.Unless(feather is > 0f and < float.PositiveInfinity && power > 0, ImagingReason.Range, (feather, power))
           let radius = new Picture.Generated(extent, new ProceduralField.Focus(region, frame, feather, power, cap.Value))
           let varied = cap.Coverage.Fold<Picture>(radius, (plane, coverage) => plane.Times(Varied(coverage, extent, cap.Least, 1f)))
           from gathered in Gathered(input, shape, varied, cap.Magnitude, identity)
           select gathered;

    private static Picture.Point Varied(Picture coverage, PixelExtent extent, float least, float value)
        => new(new Picture.Filtered(coverage, new ImageFilter.Scale(extent, Sampling.Linear)).Opaque, new ColorTransform.Range(Some((0f, least * value)), Some((1f, value))));

    private static Fin<Picture> Gathered(Picture input, BokehShape shape, Picture radii, double cap, Func<ImageFilter.BokehGather, ImageFilter.BokehGather> varied) {
        ImageFilter.BokehGather gather = varied(new(shape, radii, 0d, cap));
        return gather.Taps.Map(Picture (span) => span is 1 || shape.Iris.Obstruction is 1f ? input : new Picture.Filtered(input, gather));
    }
}
