using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Cameras;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("A lamp by where it stands: at a place of the picture in shares of its width and height, or as a light of the scene")]
public closed record FlareSource {
    public sealed record Point(Vector2 At) : FlareSource;

    public sealed record Sun : FlareSource;

    public sealed record Light(Guid Id) : FlareSource;

    public static FlareSource Default { get; } = new Point(new Vector2(0.3f, 0.4f)) { Foremost = true };

    [Description("Its disc and the light of it")] public Lamp Lamp { get; init; } = Lamp.Default;
    [Description("In front of the scene, so that nothing hides it")] public bool Foremost { get; init; }

    public EffectNeeds Needs
        => this switch {
            Point => new() { OptionalGuides = Occluders },
            Sun => new() { Guides = Occluders },
            Light { Id: var id } => new() { Guides = Occluders, Lights = [id] },
        };

    private Seq<PlaneRole> Occluders => Foremost ? [] : [PlaneRole.Depth];

    internal Fin<Option<PlacedLamp>> Located(EffectContext context)
        => this switch {
            Point { At: var at } => Some(new PlacedLamp(Lamp, context.Extent.Point(at), Foremost)),
            Sun => context.Lights.ToFin(Fault.Of(ImagingReason.Missing, this)).Bind(lights => lights.Sun.Traverse(target => Placed(target, context)).As()),
            Light { Id: var id } => context.Light(id).Bind(target => Placed(target, context)).Map(static lamp => Some(lamp)),
        };

    private Fin<PlacedLamp> Placed(Vector4 target, EffectContext context)
        => from camera in context.View
           from depth in Occluders.Traverse(role => context.Required(role)).As()
           select new PlacedLamp(Lamp, target, Foremost);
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

    [Description("Light at which the picture starts to cast shafts and to show in the glass, 0 for all of it")]
    [Range(0d, 65504d), Usual(0d, 4d)] public float Threshold { get; init; } = 0.6f;
    [Description("Light around that threshold over which it eases in")][Range(0d, 65504d), Usual(0d, 1d)] public float Knee { get; init; } = 0.1f;
    [Description("Where a picture sheds that light")] public Coverage From { get; init; } = Coverage.Whole;

    [Description("Picture hung in the opening of the lens, by whose mean light passes, which ghosts then show")] public Option<string> Opening { get; init; }
    [Description("Time that moves the rays of a star. With a hold, shafts draw their samples anew at each of its steps")] public EffectClock Clock { get; init; } = EffectClock.Default;

    private bool Casts => Shafts.Light != Vector3.Zero || Shafts.Shade is not 0f;
    private bool Gathers => Casts || Ghosts.Count > 0;
    private Seq<FlareSource> Shining => Casts || !Glass.Faces.IsEmpty || Elements.Exists(static element => element.Light != Vector3.Zero) ? Lamps : [];

    public bool Idle => Ghosts.Count is 0 && Shining.IsEmpty;

    public EffectNeeds Needs
        => Shining.Fold(new EffectNeeds { Images = Opening.ToSeq() }, static (needs, lamp) => needs + lamp.Needs)
            + (Gathers ? From.Needs : EffectNeeds.None)
            + (Elements.Exists(static element => element.Shimmer is not 0f) ? Clock.Needs : Casts ? Clock.Reseeding : EffectNeeds.None);

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) {
        (_, NodaTime.Duration time, uint period) = Clock.At(context);
        Picture light = context.Decoded(input);
        return from found in Shining.Traverse(lamp => lamp.Located(context)).As()
               let lamps = found.Somes().Strict()
               from coverage in Gathers ? From.Plane(input, context) : Option<Picture>.None
               from opening in Opening.Traverse(context.Image).As()
               let first = new ProceduralField.Flare(this, lamps, context.Working) {
                   Camera = context.Camera, Opening = opening.Map(static frame => Picture.Of(frame)), Seconds = (float)time.TotalSeconds, Draw = context.Seeded(Shafts.Seed, period),
                   Scene = lamps.Exists(static lamp => lamp.Lamp.Measured > 0f) ? Some(light) : None,
                   Source = Gathers ? Some<Picture>(new Picture.Filtered(light, new ImageFilter.BrightPass(Threshold, Knee) { From = coverage })) : None,
                   Depth = lamps.ForAll(static lamp => lamp.Foremost) ? None : context.Guide(PlaneRole.Depth),
               }
               let drawn = (Casts ? lamps.Tail : []).Fold(context.Field(first), (before, lamp) => context.Field(first with {
                   Settings = this with { Elements = [], Glass = LensPrescription.Empty, Ghosts = Ghosts with { Count = 0 } },
                   Lamps = [lamp],
                   Before = Some(before),
               }))
               select lamps.IsEmpty && Ghosts.Count is 0 ? Option<EffectResult>.None
                   : Some<EffectResult>(new EffectResult.Layer(context.Encoded(drawn)) { AddsLight = Shafts.Shade is 0f });
    }
}
