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

public sealed record FlareSource(LampPlace Place) {
    public static FlareSource Default { get; } = new(new LampPlace.Seen(new Vector2(0.3f, 0.4f))) { Foremost = true };

    public Option<Lamp> Lamp { get; init; }
    public bool Foremost { get; init; }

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

public sealed record PlacedLamp(Lamp Lamp, Either<Vector2, Vector4> Place, bool Foremost);

public sealed partial record LensPrescription {
    public static LensPrescription Empty { get; } = new() { Faces = [] };

    static Option<string> INamedValues<LensPrescription>.Described(LensPrescription value) => value.Faces.IsEmpty ? nameof(Empty) : None;
}

public sealed partial record FlareScene : IEffect<FlareScene>, IDomains<FlareScene> {
    public static Seq<DomainRule<FlareScene>> Domains { get; } = [
        DomainRule.Of(static (FlareScene state) => state.Glass, static state => LensPrescription.Empty.Cons(LensPrescription.Presets.Map(static preset => preset.Value)).Add(state.Glass).Distinct()),
    ];

    public Seq<FlareSource> Lamps { get; init; } = [FlareSource.Default];

    public Coverage From { get; init; } = Coverage.Whole;

    public Option<string> Opening { get; init; }
    public EffectClock Clock { get; init; } = EffectClock.Default;

    private bool Casts => Shafts.Light != Vector3.Zero || Shafts.Shade is not 0f;
    private bool Gathers => Casts || Ghosts.Count > 0;
    private Seq<FlareSource> Shining => Casts || !Glass.Faces.IsEmpty || Elements.Exists(static element => element.Light != Vector3.Zero) ? Lamps : [];

    public bool Idle => Ghosts.Count is 0 && Shining.IsEmpty;

    public EffectNeeds Needs
        => Shining.Fold(new EffectNeeds { Images = Opening.ToSeq() }, static (needs, lamp) => needs + lamp.Needs)
            + (Gathers ? From.Needs : EffectNeeds.None)
            + (Elements.Exists(static element => element.Shimmer != UnitsNet.Frequency.Zero) ? Clock.Needs : Casts ? Clock.Reseeding : EffectNeeds.None);

    public FlareScene Stopped(float number) => this with { Flare = Flare with { Lens = Flare.Lens.Stopped(number) } };

    public Option<EffectReach> Reach(EffectContext context) => new EffectReach(0);

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) {
        (_, NodaTime.Duration time, uint period) = Clock.At(context);
        Lamp unstated = Elements.IsEmpty && !Glass.Faces.IsEmpty ? Lamp.Sun : Lamp.Default;
        return from found in Shining.Traverse(lamp => lamp.Located(context, unstated)).As()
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

public sealed record FlareLayer(FlareScene Settings, Seq<PlacedLamp> Lamps, Gamut Working) : PictureGenerator {
    public Option<Camera> Camera { get; init; }
    public Option<LensProjection> View { get; init; }
    public Option<(PixelExtent Extent, Point Origin)> Window { get; init; }
    public int Halvings { get; init; }
    public Option<Picture> Scene { get; init; }
    public Option<Picture> From { get; init; }
    public Option<Picture> Depth { get; init; }
    public Option<Picture> Opening { get; init; }
    public float Seconds { get; init; }
    public HashSeed Draw { get; init; }
}
