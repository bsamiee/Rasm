using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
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
    public double Reach => CameraTypes.imaging_lens_reach(new imaging_lens_pupil {
        iris = new imaging_iris { squeeze = Iris.Squeeze, circumradius = Iris.Circumradius }, coma = Coma, astigmatism = Astigmatism,
    });
}

public closed record Defocus : IEffect<Defocus>, IDomains<Defocus> {
    public sealed record Uniform : Defocus;

    public sealed record Depth : Defocus {
        [Description("Focus distance. When unset, uses the selected lens or camera focus")]
        public Option<UnitsNet.Length> FocusDistance { get; init; }

        [Description("Real lens the scene is seen through. Its focus states the blur, and its opening and its glass follow its f-number, in place of those stated here. Omit to blur by the radius")]
        public Option<Lens> Lens { get; init; }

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
        DomainRule.Of(static (Defocus state) => state.Opening, static _ => EffectFiles.Picture),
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
    [Description("Picture hung in the opening, by which light passes, so that every blur takes its shape")]
    public Option<string> Opening { get; init; }
    [Description("Leaves the grain of a scan as it is and blurs the light without it, as grain lies on the film and not in the scene")]
    public bool GrainKept { get; init; }

    public bool Idle => (float)Radius.Value is 0f || Pupil.Iris.Obstruction is 1f;

    public EffectNeeds Needs => new EffectNeeds { Guides = this is Depth ? [PlaneRole.Depth] : [], Images = Opening.ToSeq() } + Radius.Needs;

    public Option<EffectReach> Reach(EffectContext context) => GrainKept ? None : Bokeh.Reach(context, Radius, Blurred);

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) {
        Picture quiet = new Picture.Filtered(input, new ImageFilter.NoiseReduction(1f, 1f, 5));
        return !GrainKept ? Bokeh.Drawn(input, context, Blurred) : Bokeh.Drawn(quiet, context, Blurred).Map(drawn => drawn.Map(result => result switch {
            EffectResult.Replacement { Pass: var blurred } => (EffectResult)new Picture.Filtered(input, new ImageFilter.Residual(quiet, blurred)),
            _ => result,
        }));
    }

    private Fin<Option<ImageFilter.Defocused>> Blurred(Picture input, EffectContext context) {
        return from opening in Opening.Traverse(context.Image).As()
               let lens = new ImageFilter.Defocused(Pupil, 0d) { Glass = Glass, Highlights = Highlights, Opening = opening.Map(static frame => Picture.Of(frame)) }
               from radius in context.Varied(input, Radius)
               from blurred in this switch {
                   Uniform => Fin.Succ(lens.Blurring(radius)),
                   Depth depth => from guide in context.Required(PlaneRole.Depth)
                                  from camera in context.WholeView
                                  from gathered in Bokeh.Depth(guide, lens, camera, radius, depth.FocusDistance, depth.Lens, depth.FocusNormal)
                                  select gathered,
                   Curvature curvature => Focal(lens, radius, curvature.Placement, curvature.Extent, curvature.Feather, curvature.Aspect, 2),
                   Tilt tilt => Focal(lens, radius, tilt.Placement, tilt.Extent, tilt.Feather, 0f, 1),
               }
               select blurred;

        Fin<Option<ImageFilter.Defocused>> Focal(ImageFilter.Defocused lens, VaryingNumber radius, FieldPlacement placement, ShortSideLength extent, ShortSideLength feather, float aspect, int power)
            => from valid in Fault.Unless(aspect is >= 0f and < float.PositiveInfinity && (float)feather is > 0f and < float.PositiveInfinity, ImagingReason.Range, (aspect, feather))
               from region in aspect switch {
                   > 0f => ShapePrimitive.Default.Sized(new Vector2(extent * aspect, extent)),
                   _ => DistanceField.Shape.Box(new Vector2(float.PositiveInfinity, extent)),
               }
               from distance in region.Drawn(placement, context.Canvas)
               let blurred = context.Drawn(distance.Through(share => float.Pow(share, power), feather))
               select lens.Blurring(radius, share => share.Match(
                   Some: held => blurred.Times(new Picture.Filtered(held, new ImageFilter.Scale(context.Extent, Resampling.Linear))), None: () => blurred));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Bokeh {
    // --- [WINDOWS]

    [Description("How far a window reads. Light that spreads wide comes from the whole picture, so it is what is near to the window alone")]
    internal static Option<EffectReach> Reach(EffectContext context, Varying<ShortSideLength> radius, Func<Picture, EffectContext, Fin<Option<ImageFilter.Defocused>>> blurred)
        => from places in radius.Follows.Traverse(place => place.Reach(context)).As()
           from reads in context.Reads
           from lens in blurred(new Picture.Frame(), context).ToOption()
           from reach in lens.Match(Some: blur => Spread(blur, context).Map(static held => held.Near) || reads(blur).ToOption(), None: static () => Some(new EffectReach(0)))
           select reach + places.IfNone(new EffectReach(0));

    [Description("A picture through a lens. None where nothing blurs")]
    internal static Fin<Option<EffectResult>> Drawn(Picture input, EffectContext context, Func<Picture, EffectContext, Fin<Option<ImageFilter.Defocused>>> blurred) {
        return blurred(input, context).Map(lens => lens.Map(blur => {
            ImageFilter.Defocused part = blur with { Window = context.Window };
            return (EffectResult)new Picture.Filtered(input, context.Window.Bind(_ => Spread(part, context)).Bind(Gathered).IfNone(part));
        }));

        Option<ImageFilter.Defocused> Gathered((ImageFilter.Defocused Lens, EffectReach Near, EffectReach Far) held)
            => context.Gathered(new EffectSweep(1 << held.Lens.Halvings, held.Lens.Spreading.Count, held.Far, (picture, found) =>
                    from lens in blurred(picture, found)
                    from whole in lens.ToFin(Fault.Of(ImagingReason.Missing, nameof(ImageFilter.Defocused)))
                    select held.Lens.Spreading.Map(Picture (far) => new Picture.Filtered(picture, whole with { Window = found.Window, Halvings = held.Lens.Halvings, Gives = Some(far) })).Strict()))
                .Map(far => held.Lens with { Far = toHashMap(held.Lens.Spreading.Zip(far)) });
    }

    [Description("The lens of a window that has its far light, how far it reads then and how far that light reads. None where no light spreads that wide")]
    private static Option<(ImageFilter.Defocused Lens, EffectReach Near, EffectReach Far)> Spread(ImageFilter.Defocused blur, EffectContext context)
        => from reads in context.Reads
           from size in EffectContext.OverviewOf(context.Canvas).ToOption()
           let lens = blur with { Halvings = EffectContext.Halvings(context.Canvas, size) }
           from near in reads(lens with { Window = None, Far = toHashMap(lens.Spreading.Map(static far => (far, (Picture)new Picture.Frame()))) }).ToOption()
           where reads(blur with { Window = None }).Match(Succ: alone => alone.Pixels > near.Pixels, Fail: static _ => true)
           from gathered in lens.Spreading.Traverse(far => reads(lens with { Window = None, Gives = Some(far) }).ToOption()).As()
           select (lens, near, gathered.Reduce(static (held, reach) => held | reach));

    // --- [LENSES]

    [Description("A lens whose blur a share holds back. None where nothing blurs")]
    internal static Option<ImageFilter.Defocused> Blurring(this ImageFilter.Defocused lens, VaryingNumber radius, Func<Option<Picture>, Option<Picture>>? shared = null, double headroom = 1d) {
        float widest = radius.Magnitude;
        return widest is 0f || lens.Pupil.Iris.Obstruction is 1f ? None : lens with { Radius = headroom * widest, Share = shared is null ? radius.Shares : shared(radius.Shares) };
    }

    internal static Fin<Option<ImageFilter.Defocused>> Depth(
        Picture depth, ImageFilter.Defocused lens, Camera camera, VaryingNumber radius,
        Option<UnitsNet.Length> focusDistance = default, Option<Lens> optics = default, Option<Vector3> focusNormal = default) {
        double reach = radius.Magnitude;
        return from validFocus in Fault.Unless(focusDistance.ForAll(static d => d > UnitsNet.Length.Zero && double.IsFinite((double)d.Meters)), ImagingReason.Range, focusDistance)
               from optical in optics.Traverse(Optical).As()
               from stated in (focusDistance || camera.Focus.Map(static held => held.Distance)).Filter(_ => optical.IsNone && reach is not 0d)
                   .Traverse(focus => LensFocus.Blurring(camera.Lens, focus, reach / camera.Lens.Extent.Height)).As()
               select (optical.Map(static held => (Lens: held, Headroom: 1d)) || stated.Map(focus => (Lens: new Lens { Focus = focus, Pupil = lens.Pupil, Glass = lens.Glass, Widest = 0f }, Headroom: 1.5d))).Bind(resolved => (lens with {
                   Depth = Some(depth),
                   Pupil = resolved.Lens.Pupil,
                   Glass = resolved.Lens.Glass,
                   Widest = resolved.Lens.Widest,
                   Closing = resolved.Lens.Closing,
                   Lens = Some((focusNormal.Fold(resolved.Lens.Focus, static (focus, normal) => focus.Facing(normal)).On(camera.Lens), camera.Lens)),
               }).Blurring(radius, headroom: resolved.Headroom));

        Fin<Lens> Optical(Lens optical)
            => from projection in camera.Rectilinear.ToFin(Fault.Of(ImagingReason.Unsupported, camera.Lens))
               from focus in focusDistance.Fold(optical.Focus, static (held, distance) => held with { Distance = distance }).Focusing
               select optical with { Focus = focus };
    }
}
