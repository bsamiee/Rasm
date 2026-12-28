using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Drawing;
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
        Picture quiet = new Picture.Filtered(input, new NoiseReduction(1f, 1f, 5));
        return !GrainKept ? Bokeh.Drawn(input, context, Blurred) : Bokeh.Drawn(quiet, context, Blurred).Map(drawn => drawn.Map(result => result switch {
            EffectResult.Replacement { Pass: var blurred } => (EffectResult)new Picture.Filtered(input, new ImageFilter.Residual(quiet, blurred)),
            _ => result,
        }));
    }

    private Fin<Option<DefocusFilter>> Blurred(Picture input, EffectContext context) {
        return from opening in Opening.Traverse(context.Image).As()
               let lens = new DefocusFilter(Pupil, 0d) { Glass = Glass, Highlights = Highlights, Opening = opening.Map(static frame => Picture.Of(frame)) }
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

        Fin<Option<DefocusFilter>> Focal(DefocusFilter lens, VaryingNumber radius, FieldPlacement placement, ShortSideLength extent, ShortSideLength feather, float aspect, int power)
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

[Description("Light as a lens out of focus spreads it. Radius is the blur in pixels where nothing else states one, and the widest any place takes")]
public sealed record DefocusFilter(LensPupil Pupil, double Radius) : ImageFilter {
    [Description("Meters to what each place shows, in red, which the lens turns into a blur")]
    public Option<Picture> Depth { get; init; }
    [Description("Focus of the lens and the view it looks through")]
    public Option<(LensFocus Focus, LensProjection View)> Lens { get; init; }
    [Description("Smallest f-number of the lens, at which its opening and its glass are stated and from which they follow that of the focus. 0 where they are stated at the one it has")]
    public float Widest { get; init; }
    [Description("Shape and turn of its blades from stop to stop, where they were measured")] public IrisClosing Closing { get; init; } = new() { Stops = [] };
    [Description("Blur of each place in pixels, in red and below 0 in front of the focus, measured elsewhere")]
    public Option<Picture> Radii { get; init; }
    [Description("Share of the blur at each place, from 0 to 1 in red")]
    public Option<Picture> Share { get; init; }
    [Description("Picture this filter made of what the scene hides. The alpha of the scene is then the share of a pixel it holds")]
    public Option<Picture> Behind { get; init; }
    [Description("Distances before and behind the focus that stay sharp")]
    public (UnitsNet.Length Before, UnitsNet.Length Behind) Zone { get; init; }
    [Description("Factors on the blur in front of the focus and behind it")]
    public Vector2 Strength { get; init; } = Vector2.One;
    public Vector4 ChannelScale { get; init; } = Vector4.One;
    public LensGlass Glass { get; init; } = LensGlass.Default;
    [Description("Picture hung in the opening, by which light passes")] public Option<Picture> Opening { get; init; }
    [Description("Stops by which clipped white was brighter than the picture holds")] public float Highlights { get; init; }
    [Description("Most pixels from the middle of a blur to its rim")] public float Detail { get; init; } = 8f;
    [Description("The same for a light so bright that its blur shows by itself")] public float HighlightDetail { get; init; } = 32f;
    public WrapMode Border { get; init; } = WrapMode.Clamp;
    [Description("Size of the whole picture and the first pixel of this part in it. The radius and the view of the lens are those of the whole")]
    public Option<(PixelExtent Extent, Point Origin)> Window { get; init; }
    [Description("Light that spreads wide on either side of the focus and the blur of it, as this filter gives them of the whole picture. A part then reads what is near to it alone")]
    public HashMap<(bool Front, bool Radius), Picture> Far { get; init; }
    [Description("Times the whole picture was halved to that light")] public int Halvings { get; init; }
    [Description("Gives one of those pictures in place of the blurred one")] public Option<(bool Front, bool Radius)> Gives { get; init; }

    [Description("Every picture of far light it reads")]
    internal Seq<(bool Front, bool Radius)> Spreading {
        get {
            bool stated = Depth.IsSome || Radii.IsSome;
            bool before = stated ? Radii.IsSome || Strength.X > 0f : Radius < 0d;
            bool behind = stated || Share.IsSome || !before;
            return Seq((Front: true, Blurs: before), (Front: false, Blurs: behind)).Filter(static side => side.Blurs)
                .Bind(static side => Seq((side.Front, Radius: false), (side.Front, Radius: true))).Strict();
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Bokeh {
    // --- [WINDOWS]

    [Description("How far a window reads. Light that spreads wide comes from the whole picture, so it is what is near to the window alone")]
    internal static Option<EffectReach> Reach(EffectContext context, Varying<ShortSideLength> radius, Func<Picture, EffectContext, Fin<Option<DefocusFilter>>> blurred)
        => from places in radius.Follows.Traverse(place => place.Reach(context)).As()
           from reads in context.Reads
           from lens in blurred(new Picture.Frame(), context).ToOption()
           from reach in lens.Match(Some: blur => Spread(blur, context).Map(static held => held.Near) || reads(blur).ToOption(), None: static () => Some(new EffectReach(0)))
           select reach + places.IfNone(new EffectReach(0));

    [Description("A picture through a lens. None where nothing blurs")]
    internal static Fin<Option<EffectResult>> Drawn(Picture input, EffectContext context, Func<Picture, EffectContext, Fin<Option<DefocusFilter>>> blurred) {
        return blurred(input, context).Map(lens => lens.Map(blur => {
            DefocusFilter part = blur with { Window = context.Window };
            return (EffectResult)new Picture.Filtered(input, context.Window.Bind(_ => Spread(part, context)).Bind(Gathered).IfNone(part));
        }));

        Option<DefocusFilter> Gathered((DefocusFilter Lens, EffectReach Near, EffectReach Far) held)
            => context.Gathered(new EffectSweep(1 << held.Lens.Halvings, held.Lens.Spreading.Count, held.Far, (picture, found) =>
                    from lens in blurred(picture, found)
                    from whole in lens.ToFin(Fault.Of(ImagingReason.Missing, nameof(DefocusFilter)))
                    select held.Lens.Spreading.Map(Picture (far) => new Picture.Filtered(picture, whole with { Window = found.Window, Halvings = held.Lens.Halvings, Gives = Some(far) })).Strict()))
                .Map(far => held.Lens with { Far = toHashMap(held.Lens.Spreading.Zip(far)) });
    }

    [Description("The lens of a window that has its far light, how far it reads then and how far that light reads. None where no light spreads that wide")]
    private static Option<(DefocusFilter Lens, EffectReach Near, EffectReach Far)> Spread(DefocusFilter blur, EffectContext context)
        => from reads in context.Reads
           from size in EffectContext.OverviewOf(context.Canvas).ToOption()
           let lens = blur with { Halvings = EffectContext.Halvings(context.Canvas, size) }
           from near in reads(lens with { Window = None, Far = toHashMap(lens.Spreading.Map(static far => (far, (Picture)new Picture.Frame()))) }).ToOption()
           where reads(blur with { Window = None }).Match(Succ: alone => alone.Pixels > near.Pixels, Fail: static _ => true)
           from gathered in lens.Spreading.Traverse(far => reads(lens with { Window = None, Gives = Some(far) }).ToOption()).As()
           select (lens, near, gathered.Reduce(static (held, reach) => held | reach));

    // --- [LENSES]

    [Description("A lens whose blur a share holds back. None where nothing blurs")]
    internal static Option<DefocusFilter> Blurring(this DefocusFilter lens, VaryingNumber radius, Func<Option<Picture>, Option<Picture>>? shared = null, double headroom = 1d) {
        float widest = radius.Magnitude;
        return widest is 0f || lens.Pupil.Iris.Obstruction is 1f ? None : lens with { Radius = headroom * widest, Share = shared is null ? radius.Shares : shared(radius.Shares) };
    }

    internal static Fin<Option<DefocusFilter>> Depth(
        Picture depth, DefocusFilter lens, Camera camera, VaryingNumber radius,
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
