using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Drawing;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Cameras;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("A lamp a lens looks at")]
public sealed record FlareSource(LampPlace Place) {
    public static FlareSource Default { get; } = new(new LampPlace.Seen(new Vector2(0.3f, 0.4f))) { Foremost = true };

    [Description("Its disc and the light of it. Where none is stated, the sun behind glass that is traced, and a disc as white as the picture under what is drawn by hand")]
    public Option<Lamp> Lamp { get; init; }
    [Description("In front of the scene, so that nothing hides it")] public bool Foremost { get; init; }

    public EffectNeeds Needs => Place.Needs + (Place is LampPlace.Seen ? new EffectNeeds { OptionalGuides = Occluders } : new EffectNeeds { Guides = Occluders });

    private Seq<PlaneRole> Occluders => Foremost ? [] : [PlaneRole.Depth];

    internal Fin<Option<PlacedLamp>> Located(EffectContext context, Lamp unstated) {
        PlacedLamp Standing(Either<Vector2, Vector4> place) => new(Lamp.IfNone(unstated), place, Foremost);

        return Place is LampPlace.Seen { Share: var share }
            ? Some(Standing(context.Canvas.Point(share) - new Vector2(context.Origin.X, context.Origin.Y)))
            : Place.In(context).Bind(standing => standing.Traverse(place =>
                from camera in context.View
                from depth in Occluders.Traverse(role => context.Required(role)).As()
                from target in place.From(camera).ToFin(Fault.Of(ImagingReason.Range, place))
                select Standing(target)).As());
    }
}

[Description("A lamp where a camera sees it: at a pixel of the picture, or at a point of the world, which a last number of 0 turns into a direction")]
public sealed record PlacedLamp(Lamp Lamp, Either<Vector2, Vector4> Place, bool Foremost);

public sealed partial record LensPrescription {
    [Description("No glass, which reflects nothing")] public static LensPrescription Empty { get; } = new() { Faces = [] };

    static Option<string> INamedValues<LensPrescription>.Described(LensPrescription value) => value.Faces.IsEmpty ? nameof(Empty) : None;
}

[Description("Light that lamps and the bright parts of a picture leave in a lens and in the air before it: elements drawn by hand, ghosts traced through the glass, images of the picture and shafts")]
public sealed partial record FlareScene : IEffect<FlareScene>, IDomains<FlareScene> {
    public static Seq<DomainRule<FlareScene>> Domains { get; } = [
        DomainRule.Of(static (FlareScene state) => state.Glass, static state => LensPrescription.Empty.Cons(LensPrescription.Presets.Map(static preset => preset.Value)).Add(state.Glass).Distinct()),
    ];

    [Description("Lamps seen through the lens, each with shafts of its own")] public Seq<FlareSource> Lamps { get; init; } = [FlareSource.Default];

    [Description("Where the picture sheds the light that casts shafts and shows in the glass")] public Coverage From { get; init; } = Coverage.Whole;

    [Description("Picture hung in the opening of the lens, by whose mean light passes, which ghosts then show")] public Option<string> Opening { get; init; }
    [Description("Time that moves the rays of a star. With a hold, shafts draw their samples anew at each of its steps")] public EffectClock Clock { get; init; } = EffectClock.Default;

    private bool Casts => Shafts.Light != Vector3.Zero || Shafts.Shade is not 0f;
    private bool Gathers => Casts || Ghosts.Count > 0;
    private Lamp Unstated => Elements.IsEmpty && !Glass.Faces.IsEmpty ? Lamp.Sun : Lamp.Default;
    private Seq<FlareSource> Shining => Casts || !Glass.Faces.IsEmpty || Elements.Exists(static element => element.Light != Vector3.Zero) ? Lamps : [];

    public bool Idle => Ghosts.Count is 0 && Shining.IsEmpty;

    public EffectNeeds Needs
        => Shining.Fold(new EffectNeeds { Images = Opening.ToSeq() }, static (needs, lamp) => needs + lamp.Needs)
            + (Gathers ? From.Needs : EffectNeeds.None)
            + (Elements.Exists(static element => element.Shimmer != UnitsNet.Frequency.Zero) ? Clock.Needs : Casts ? Clock.Reseeding : EffectNeeds.None);

    [Description("The same flare through this lens closed to another f-number")]
    public FlareScene Stopped(float number) => this with { Flare = Flare with { Lens = Flare.Lens.Stopped(number) } };

    [Description("What lies far from a pixel is read in the whole picture at a small size, so a window needs nothing around it")]
    public Option<EffectReach> Reach(EffectContext context) => new EffectReach(0);

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) {
        (_, NodaTime.Duration time, uint period) = Clock.At(context);
        return from found in Shining.Traverse(lamp => lamp.Located(context, Unstated)).As()
               let lamps = found.Somes().Strict()
               from whole in context.Entire(input)
               from coverage in Gathers ? From.Plane(whole.Input, whole.Context) : Option<Picture>.None
               from opening in Opening.Traverse(context.Image).As()
               select lamps.IsEmpty && Ghosts.Count is 0 ? Option<EffectResult>.None
                   : Some<EffectResult>(new EffectResult.Layer(context.Encoded(context.Generated(new FlareLayer(this, lamps, context.Working) {
                       Camera = context.Camera,
                       View = whole.Context.Camera.Map(static camera => camera.Lens),
                       Window = context.Window,
                       Halvings = whole.Halvings,
                       Scene = Gathers || lamps.Exists(static lamp => lamp.Lamp.Measured > 0f) ? Some(whole.Context.Decoded(whole.Input)) : None,
                       From = coverage,
                       Depth = lamps.ForAll(static lamp => lamp.Foremost) ? None : whole.Context.Guide(PlaneRole.Depth),
                       Opening = opening.Map(static frame => Picture.Of(frame)),
                       Seconds = (float)time.TotalSeconds,
                       Draw = context.Seeded(Shafts.Seed, period),
                   }))) { AddsLight = Shafts.Shade is 0f });
    }
}

[Description("Light a lens and the air add to a picture, linear. Alpha holds the share of the picture its shafts hold back")]
public sealed record FlareLayer(FlareScene Settings, Seq<PlacedLamp> Lamps, Gamut Working) : PictureGenerator {
    [Description("Camera that sees its lamps, unset where each stands at a pixel. In a part of a picture it sees that part")] public Option<Camera> Camera { get; init; }
    [Description("View of the whole picture, in which the axis of the lens lies")] public Option<LensProjection> View { get; init; }
    [Description("Size of the whole picture and the first pixel of this part in it")] public Option<(PixelExtent Extent, Point Origin)> Window { get; init; }
    [Description("Times the whole picture was halved to its scene, coverage and depth")] public int Halvings { get; init; }
    [Description("All of the picture, linear, in which lamps are measured and whose bright light casts shafts and shows in the glass")] public Option<Picture> Scene { get; init; }
    [Description("Share of its light each place of the scene may give")] public Option<Picture> From { get; init; }
    [Description("Meters to each surface, which hides a lamp behind it")] public Option<Picture> Depth { get; init; }
    [Description("Picture hung in the opening of the lens")] public Option<Picture> Opening { get; init; }
    [Description("Time that moves the rays of a star")] public float Seconds { get; init; }
    [Description("Draw of the samples along its shafts")] public HashSeed Draw { get; init; }
}
