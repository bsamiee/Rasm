using System.ComponentModel.DataAnnotations;
using System.Drawing;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Files;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using UnitsNet;

namespace Rasm.Imaging.Cameras;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed partial record LensPupil {
    public double Reach => CameraTypes.imaging_lens_reach(new imaging_lens_pupil {
        iris = new imaging_iris { squeeze = Iris.Squeeze, circumradius = Iris.Circumradius }, coma = Coma, astigmatism = Astigmatism,
    });
}

public closed record Defocus : IEffect<Defocus>, IDomains<Defocus> {
    public sealed record Uniform : Defocus;

    public sealed record Depth : Defocus {
        public Option<UnitsNet.Length> FocusDistance { get; init; }
        public Option<Lens> Lens { get; init; }
        public Option<Vector3> FocusNormal { get; init; }
    }

    public sealed record Curvature(
        [property: Range(0d, double.PositiveInfinity)] float Aspect = 1f) : Defocus {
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
    public LensPupil Pupil { get; init; } = LensPupil.Round;
    public LensGlass Glass { get; init; } = LensGlass.Default;

    [Range(0d, 12d)][Usual(0d, 4d)] public float Highlights { get; init; }

    public Option<string> Opening { get; init; }
    public bool GrainKept { get; init; }
    public NoiseRemoval Grain { get; init; } = new(Chroma: 1f);

    public bool Idle => (float)Radius.Value is 0f || Pupil.Iris.Obstruction is 1f;
    public EffectNeeds Needs => new EffectNeeds { Guides = this is Depth ? [PlaneRole.Depth] : [], Images = Opening.ToSeq() } + Radius.Needs + (GrainKept ? Grain.Needs : EffectNeeds.None);

    public Option<EffectReach> Reach(EffectContext context)
        => from lens in Bokeh.Reach(context, Radius, Blurred)
           from grain in GrainKept ? Grain.Reach(context) : Some(new EffectReach(0))
           select lens + grain;

    public Option<Func<PixelReader, IRenderer, IO<Defocus>>> Measuring()
        => GrainKept ? Grain.Measuring().Map<Func<PixelReader, IRenderer, IO<Defocus>>>(measure => (pixels, renderer) =>
            measure(pixels, renderer).Map(grain => this with { Grain = grain })) : None;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => !GrainKept || Grain.Idle ? Bokeh.Drawn(input, context, Blurred)
            : from reduced in Grain.Pass(input, context)
              let quiet = reduced.Map(result => result is EffectResult.Replacement held ? held.Pass : input).IfNone(input)
              from drawn in Bokeh.Drawn(quiet, context, Blurred)
              select drawn.Map(result => result is EffectResult.Replacement { Pass: var blurred }
                  ? (EffectResult)new Picture.Filtered(input, new ImageFilter.Residual(quiet, blurred)) : result);

    private Fin<Option<DefocusFilter>> Blurred(Picture input, EffectContext context) {
        return from opening in Opening.Traverse(context.Image).As()
               let lens = new DefocusFilter(Pupil, 0d) { Glass = Glass, Highlights = Highlights, Opening = opening.Map(static frame => Picture.Of(frame)) }
               from radius in context.Varied(input, Radius)
               from blurred in this switch {
                   Uniform => lens.Blurring(radius),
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

public sealed record DefocusFilter(LensPupil Pupil, double Radius) : ImageFilter {
    public Option<Picture> Depth { get; init; }
    public Option<(LensFocus Focus, LensProjection View)> Lens { get; init; }
    public float Widest { get; init; }
    public IrisClosing Closing { get; init; } = new() { Stops = [] };
    public Option<Picture> Radii { get; init; }
    public Option<Picture> Share { get; init; }
    public Option<Picture> Behind { get; init; }
    public (UnitsNet.Length Before, UnitsNet.Length Behind) Zone { get; init; }
    public Vector2 Strength { get; init; } = Vector2.One;
    public Vector4 ChannelScale { get; init; } = Vector4.One;
    public LensGlass Glass { get; init; } = LensGlass.Default;
    public Option<Picture> Opening { get; init; }
    public float Highlights { get; init; }
    public float Detail { get; init; } = 8f;
    public float HighlightDetail { get; init; } = 32f;
    public WrapMode Border { get; init; } = WrapMode.Clamp;
    public Option<(PixelExtent Extent, Point Origin)> Window { get; init; }
    public HashMap<(bool Front, bool Radius), Picture> Far { get; init; }
    public int Halvings { get; init; }
    public Option<(bool Front, bool Radius)> Gives { get; init; }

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

    internal static Option<EffectReach> Reach(EffectContext context, Varying<ShortSideLength> radius, Func<Picture, EffectContext, Fin<Option<DefocusFilter>>> blurred)
        => from places in radius.Follows.IfNone(Coverage.Whole).Reach(context)
           from reads in context.Reads
           from lens in blurred(new Picture.Frame(), context).ToOption()
           from reach in lens.Match(Some: blur => Spread(blur, context).Map(static held => held.Near) || reads(blur).ToOption(), None: static () => Some(new EffectReach(0)))
           select reach + places;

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

    private static Option<(DefocusFilter Lens, EffectReach Near, EffectReach Far)> Spread(DefocusFilter blur, EffectContext context)
        => from reads in context.Reads
           from size in EffectContext.OverviewOf(context.Canvas).ToOption()
           let lens = blur with { Halvings = EffectContext.Halvings(context.Canvas, size) }
           from near in reads(lens with { Window = None, Far = toHashMap(lens.Spreading.Map(static far => (far, (Picture)new Picture.Frame()))) }).ToOption()
           where reads(blur with { Window = None }).Match(Succ: alone => alone.Pixels > near.Pixels, Fail: static _ => true)
           from gathered in lens.Spreading.Traverse(far => reads(lens with { Window = None, Gives = Some(far) }).ToOption()).As()
           select (lens, near, gathered.Reduce(static (held, reach) => held | reach));

    // --- [LENSES]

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
