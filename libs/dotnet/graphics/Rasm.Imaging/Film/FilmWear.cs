using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Drawing;
using Rasm.Editing.Properties;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Media;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using UnitsNet;

namespace Rasm.Imaging.Film;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Point of a scratch drawn by hand, in shares of the size of its marks")]
public sealed record FilmPoint(float Across, float Along) {
    [Description("Width against the one the marks state")][Range(0d, 100d)] public float Width { get; init; } = 1f;
    [Description("Depth and density against theirs")][Range(0d, 100d)] public float Pressure { get; init; } = 1f;
}

public sealed partial record FilmMarks {
    [Description("Points a mark of the shape Path runs through")] public Seq<FilmPoint> Points { get; init; }

    public override string ToString() => Presets.Titled(this);
}

public sealed partial record FilmGauge {
    public override string ToString() => Presets.Titled(this);

    [Description("Whether one frame follows another")]
    internal bool Runs => Rate != Frequency.Zero;

    [Description("Scene in the gate, which is the one its frame of film began with and stays while the film stands. It is the picture in hand where no frame follows another, and where the shot begins after that frame did")]
    internal Fin<(Picture Input, EffectContext Context)> Scene(Picture input, EffectContext context, EffectClock clock, Option<FilmStop> stop) {
        NodaTime.Duration time = clock.At(context).Held;
        NodaTime.Duration stood = stop.Map(held => held.Stood(time)).IfNone(NodaTime.Duration.Zero);
        double rate = Rate.Hertz.ToDouble();
        NodaTime.Duration began = Runs
            ? NodaTime.Duration.FromSeconds(FilmTypes.film_frame_index(new Film_gauge { rate = (float)rate }, (time - stood).TotalSeconds) / rate)
            : time - stood;
        return clock.When(context, began).Filter(shown => (Runs || stood > NodaTime.Duration.Zero) && context.Numbered(shown) != context.Number)
            .Map(shown => stood > NodaTime.Duration.Zero ? context.At(shown) : context.At(shown).IfFail(_ => (input, context)))
            .IfNone((input, context));
    }
}

public sealed partial record FilmDamage {
    public override string ToString() => Presets.Titled(this);
}

public sealed partial record FilmGate {
    public override string ToString() => Presets.Titled(this);
}

public sealed partial record LightLeak {
    public override string ToString() => Presets.Titled(this);
}

[Description("What a strip of film and the gate it runs through went through")]
public sealed record FilmWear : IDomains<FilmWear> {
    public static Seq<DomainRule<FilmWear>> Domains { get; } = [
        DomainRule.Of(static (FilmWear state) => state.Damage, static state => FilmDamage.Presets.Offered(state.Damage)),
        DomainRule.Of(static (FilmWear state) => state.Gate, static state => FilmGate.Presets.Offered(state.Gate.ToSeq())),
    ];

    public static FilmWear Default { get; } = new() { Gate = FilmGate.Projector, Marks = [FilmMarks.Dust, FilmMarks.Lint, FilmMarks.Scratches, FilmMarks.Abrasion] };
    public static FilmWear Vintage { get; } = Default with { Damage = FilmDamage.Aged };
    public static FilmWear GateHair { get; } = Default with { Marks = [FilmMarks.Dust, FilmMarks.GateHair] };
    public static FilmWear Dusty { get; } = new() { Marks = [FilmMarks.Dust with { Density = 42f }, FilmMarks.Lint with { Density = 2.1f }] };
    public static FilmWear Damaged { get; } = Default with {
        Damage = FilmDamage.Aged with { FadingCyan = 0.4f, FadingMagenta = 0.1f, FadingYellow = 0.25f, Unevenness = 0.05f },
        Marks = [
            FilmMarks.Dust with { Density = 30f }, FilmMarks.Lint with { Density = 1.4f }, FilmMarks.Scratches with { Density = 0.54f }, FilmMarks.RunningScratch, FilmMarks.Abrasion,
            FilmMarks.Cinch, FilmMarks.Chips, FilmMarks.Mold, FilmMarks.Water,
        ],
    };

    [Description("Age of the strip, and the light its marks are seen by")] public FilmDamage Damage { get; init; } = FilmDamage.Default;

    [Description("Gate the film runs through. Omit for a picture that stands still and whole, without the marks of a gate")] public Option<FilmGate> Gate { get; init; }

    [Description("Marks of the strip and of the gate alike, as each says where it is")] public Seq<FilmMarks> Marks { get; init; }

    [Description("Runs of frames on which scattered marks come more or less often, as at the end of a reel")] public Seq<FilmEvent> Events { get; init; }

    [Description("Whether the strip itself shows age or marks")]
    public bool Wears
        => Damage is not { FadingCyan: 0f, FadingMagenta: 0f, FadingYellow: 0f, Stain: 0f, Unevenness: 0f }
            || Marks.Exists(marks => marks.Place is FilmPlace.Strip && (marks.Density is 0f || Damage.Marking.Amount > 0f));
}

[Description("Frame of film a picture is drawn as")]
public sealed record FilmRun(
    [property: Description("Pixels of the whole frame")] PixelExtent Extent,
    [property: Description("Time of the shot at which the frame is seen")] NodaTime.Duration Time) {
    [Description("Strip the frame belongs to. Another number gives other marks, grain and motion")] public uint Reel { get; init; }

    [Description("Pixel of the frame at the first pixel of a picture that is one part of it")] public Point Origin { get; init; }

    [Description("Pictures that marks of the shape Picture take, as light that passes, all of one size")] public Seq<Picture> Drawings { get; init; }

    [Description("Share of the scattered marks that stay at each place of the frame, in red")] public Option<Picture> Guide { get; init; }

    [Description("Heat of film that burns, as ImageFilter.Heated gives it. Omit to work it out from the picture, which is then all of the frame")] public Option<Picture> Heat { get; init; }

    internal static Fin<FilmRun> Of(EffectContext context, NodaTime.Duration time, HashSeed seed, Seq<string> drawings, Option<Picture> guide)
        => from files in drawings.Traverse(path => context.Image(path)).As()
           select new FilmRun(context.Canvas, time) {
               Reel = unchecked((uint)seed.Seed) ^ seed.Stream,
               Origin = context.Window.Map(static held => held.Origin).IfNone(default(Point)),
               Drawings = files.Map(file => Fitted(Picture.Of(file, ColorEncoding.Linear(context.Working)).Straight, file.Extent, files[0].Extent)).Strict(),
               Guide = guide,
           };

    private static Picture Fitted(Picture drawing, PixelExtent held, PixelExtent wanted) => held == wanted ? drawing : new Picture.Filtered(drawing, new ImageFilter.Scale(wanted, Sampling.Linear));
}

[Description("A finished picture as worn film shows it: the light that leaked in, then the age and marks of the strip, then the gate")]
public sealed record WornFilm(FilmWear Wear) : IEffect<WornFilm>, IDomains<WornFilm> {
    public static Seq<DomainRule<WornFilm>> Domains { get; } = [
        DomainRule.Of(static (WornFilm state) => state.Gauge, static state => FilmGauge.Presets.Offered(state.Gauge)),
        DomainRule.Of(static (WornFilm state) => state.Stock, static state => FilmStock.Presets.Offered(state.Stock)),
    ];

    public static WornFilm Default { get; } = new(FilmWear.Default);
    public static WornFilm GateHair { get; } = new(FilmWear.GateHair);
    public static WornFilm Vintage { get; } = new(FilmWear.Vintage);
    public static WornFilm Damaged { get; } = new(FilmWear.Damaged);
    public static WornFilm Flicker { get; } = new(new FilmWear {
        Gate = FilmGate.Camera with { WeaveAcross = UnitsNet.Length.Zero, WeaveAlong = UnitsNet.Length.Zero, Jump = UnitsNet.Length.Zero, Flicker = 0.03f, Flutter = Frequency.FromHertz(12) },
    });
    public static WornFilm Leaking { get; } = new(new FilmWear()) { Leaks = [LightLeak.CameraBack] };

    [Description("Film the picture lies on")] public FilmGauge Gauge { get; init; } = FilmGauge.Super35;

    [Description("Film whose layers a scratch cuts through")] public FilmStock Stock { get; init; } = FilmStock.Vision2383;

    [Description("Whether the marks lie on the negative the picture was printed from, where dust prints white")] public bool Negative { get; init; }

    [Description("Light that reached the film past the lens")] public Seq<LightLeak> Leaks { get; init; }

    [Description("Film that sticks in the gate. The picture stands, and creeps on where the wear has a gate")] public Option<FilmStop> Stop { get; init; }

    [Description("Pictures that marks of the shape Picture take, as light that passes. A mark names one by its place, counted from 1")] public Seq<string> Drawings { get; init; }

    [Description("Where scattered marks fall. A mask keeps a face clean of them")] public Coverage Marked { get; init; } = Coverage.Whole;

    [Description("Number the first frame of the shot has on the strip")] public int First { get; init; }

    public EffectClock Clock { get; init; } = EffectClock.Default;

    public int Seed { get; init; }

    public bool Idle => Leaks.IsEmpty && Stop.IsNone && Wear.Gate.IsNone && !Wear.Wears;

    public EffectNeeds Needs => EffectNeeds.FromSettings(this) + Clock.Needs + new EffectNeeds { Images = Drawings, Time = Stop.IsSome, Shot = Stop.IsSome || Gauge.Runs };

    public Option<EffectReach> Reach(EffectContext context)
        => context.Reads.Filter(_ => Marked.Layers.IsEmpty).Bind(reads =>
            FilmRun.Of(context, Clock.At(context).Held, context.Seeded(Seed), [], None).Bind(run => reads(new ImageFilter.Worn(this, run, context.Working))).ToOption());

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) {
        NodaTime.Duration time = Clock.At(context).Held;
        return from scene in Gauge.Scene(input, context, Clock, Stop)
               from guide in Marked.Plane(scene.Input, scene.Context)
               from run in FilmRun.Of(context, time, context.Seeded(Seed), Drawings, guide)
               select Some<EffectResult>(context.Encoded(new Picture.Filtered(scene.Context.Decoded(scene.Input), new ImageFilter.Worn(this, run, context.Working))));
    }
}
