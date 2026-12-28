using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Drawing;
using Rasm.Editing.Properties;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Masks;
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

    [Description("The same marks so many times as often")] public FilmMarks Times(float share) => this with { Density = share * Density };
}

public sealed partial record FilmContact {
    internal bool Fades => FadingCyan > 0f || FadingMagenta > 0f || FadingYellow > 0f;
}

public sealed partial record FilmStop {
    [Description("Time the film has stood in the gate at a time of the shot")]
    public NodaTime.Duration Stood(NodaTime.Duration time)
        => NodaTime.Duration.FromSeconds(FilmTypes.imaging_film_stood(new imaging_film_stop { start = (float)Start.TotalSeconds, length = (float)Length.TotalSeconds }, time.TotalSeconds));
}

public sealed partial record FilmGauge {
    [Description("Whether one frame follows another")]
    internal bool Runs => Rate != Frequency.Zero;

    [Description("Number of the frame that shows once the film has run for a time")]
    internal int Shown(NodaTime.Duration running) => FilmTypes.imaging_film_frame_index(new imaging_film_gauge { rate = (float)Rate.Hertz }, running.TotalSeconds);

    [Description("What finding the scene in the gate reads")]
    internal EffectNeeds Needs(EffectClock clock, Option<FilmStop> stop) => clock.Needs + new EffectNeeds { Time = stop.IsSome, Shot = stop.IsSome || Runs };

    [Description("Scene in the gate, which is the one its frame of film began with and stays while the film stands. It is the picture in hand where no frame follows another, and where the shot begins after that frame did")]
    internal Fin<(Picture Input, EffectContext Context)> Scene(Picture input, EffectContext context, EffectClock clock, Option<FilmStop> stop) {
        NodaTime.Duration time = clock.At(context).Held;
        NodaTime.Duration stood = stop.Map(held => held.Stood(time)).IfNone(NodaTime.Duration.Zero);
        NodaTime.Duration began = Runs ? NodaTime.Duration.FromSeconds(Shown(time - stood) / (double)Rate.Hertz) : time - stood;
        return clock.When(context, began).Filter(shown => (Runs || stood > NodaTime.Duration.Zero) && context.Numbered(shown) != context.Number)
            .Map(shown => stood > NodaTime.Duration.Zero ? context.At(shown)
                : context.Neighbor(context.Numbered(shown)).Map(found => found.Map(static held => (held.Input, held.Context)).IfNone((input, context))))
            .IfNone((input, context));
    }
}

[Description("What a strip of film and the gate it runs through went through")]
public sealed record FilmWear : INamedValues<FilmWear> {
    public static FilmWear Default { get; } = new() { Gate = FilmGate.Projector, Marks = [FilmMarks.Dust, FilmMarks.Lint, FilmMarks.Scratches, FilmMarks.Abrasion] };
    public static FilmWear Vintage { get; } = Default with { Damage = FilmDamage.Aged };
    public static FilmWear GateHair { get; } = Default with { Marks = [FilmMarks.Dust, FilmMarks.GateHair] };
    public static FilmWear Dusty { get; } = new() { Marks = [FilmMarks.Dust.Times(2.8f), FilmMarks.Lint.Times(6f)] };
    public static FilmWear Damaged { get; } = Default with {
        Damage = FilmDamage.Aged with { FadingCyan = 0.4f, FadingMagenta = 0.1f, FadingYellow = 0.25f, Unevenness = 0.05f },
        Marks = [
            FilmMarks.Dust.Times(2f), FilmMarks.Lint.Times(4f), FilmMarks.Scratches.Times(6f), FilmMarks.RunningScratch, FilmMarks.Abrasion,
            FilmMarks.Cinch, FilmMarks.Chips, FilmMarks.Mold, FilmMarks.Water,
        ],
    };

    public static Seq<Preset<FilmWear>> Presets { get; } = [
        new("projected", "Projected", Default), new("vintage", "Vintage", Vintage), new("gate_hair", "Gate hair", GateHair), new("dusty", "Dusty", Dusty), new("damaged", "Damaged", Damaged),
        .. FilmDamage.Presets.Filter(static preset => preset.Value.Contact.Fades)
            .Map(static preset => preset.Map(static damage => new FilmWear { Damage = damage, Marks = [FilmMarks.Dust, FilmMarks.ShortFibers] })),
        .. FilmMarks.Presets.Filter(static preset => preset.Value.Seepage.Reach > UnitsNet.Length.Zero)
            .Map(static preset => preset.Map(static marks => new FilmWear { Marks = [marks] })),
    ];

    static Seq<(string Name, FilmWear Value)> INamedValues<FilmWear>.NamedValues => Presets.Map(static preset => (preset.Title, preset.Value));

    static Option<string> INamedValues<FilmWear>.Described(FilmWear value) => value is { Gate.IsNone: true, Wears: false } ? nameof(None) : None;

    [Description("Age of the strip, and the light its marks are seen by")] public FilmDamage Damage { get; init; } = FilmDamage.Default;

    [Description("Gate the film runs through. Omit for a picture that stands still and whole, without the marks of a gate")] public Option<FilmGate> Gate { get; init; }

    [Description("Marks of the strip and of the gate alike, as each says where it is")] public Seq<FilmMarks> Marks { get; init; }

    [Description("Pictures that marks of the shape Picture take, as light that passes. A mark names one by its place, counted from 1")] public Seq<string> Drawings { get; init; }

    [Description("Runs of frames on which scattered marks come more or less often, as at the end of a reel")] public Seq<FilmEvent> Events { get; init; }

    [Description("Whether the strip itself shows age or marks")]
    public bool Wears
        => Damage is not { FadingCyan: 0f, FadingMagenta: 0f, FadingYellow: 0f, Stain: 0f, Unevenness: 0f, Contact.Fades: false }
            || Marks.Exists(marks => marks.Place is FilmPlace.Strip && (marks is { Density: 0f, Gained: 0f }
                || (Damage.Marking.Amount > 0f && (marks.Density > 0f || Damage.Marking.Runs > 0))));
}

[Description("Frame of film a picture is drawn as")]
public sealed record FilmRun(
    [property: Description("Pixels of the whole frame")] PixelExtent Extent,
    [property: Description("Time of the shot at which the frame is seen")] NodaTime.Duration Time) {
    [Description("Strip the frame belongs to. Another number gives other marks, grain and motion")] public uint Reel { get; init; }

    [Description("Pixel of the frame at the first pixel of a picture that is one part of it")] public Point Origin { get; init; }

    [Description("Pictures the wear names, opened and all of one size. Those of the print follow those of the camera film")] public Seq<Picture> Drawings { get; init; }

    [Description("Share of the scattered marks that stay at each place of the frame, in red")] public Option<Picture> Guide { get; init; }

    internal static Fin<FilmRun> Of(EffectContext context, NodaTime.Duration time, HashSeed seed, Seq<string> drawings, Option<Picture> guide)
        => from files in drawings.Traverse(path => context.Image(path)).As()
           select new FilmRun(context.Canvas, time) {
               Reel = unchecked((uint)seed.Seed) ^ seed.Stream,
               Origin = context.Origin,
               Drawings = files.Map(file => Fitted(Picture.Of(file, ColorEncoding.Linear(context.Working)).Straight, file.Extent, files[0].Extent)).Strict(),
               Guide = guide,
           };

    private static Picture Fitted(Picture drawing, PixelExtent held, PixelExtent wanted) => held == wanted ? drawing : new Picture.Filtered(drawing, new ImageFilter.Scale(wanted, Resampling.Linear));
}

[Description("A finished picture as worn film shows it: the light that leaked in, then the age and marks of the strip, then the gate")]
public sealed record WornFilm(FilmWear Wear) : IEffect<WornFilm> {
    public static WornFilm Default { get; } = new(FilmWear.Default);
    public static WornFilm Flicker { get; } = new(new FilmWear {
        Gate = FilmGate.Camera with { WeaveAcross = UnitsNet.Length.Zero, WeaveAlong = UnitsNet.Length.Zero, Jump = UnitsNet.Length.Zero, Flicker = 0.03f, Flutter = Frequency.FromHertz(12) },
    });
    public static WornFilm Leaking { get; } = new(new FilmWear()) { Leaks = [LightLeak.CameraBack] };

    [Description("Every wear and every leak by itself, and the flicker of a lamp")]
    public static Seq<Preset<WornFilm>> Presets { get; } = [
        .. FilmWear.Presets.Map(static preset => preset.Map(static wear => new WornFilm(wear))),
        .. LightLeak.Presets.Map(static preset => preset.Map(static leak => Leaking with { Leaks = [leak] })),
        new("flicker", "Flicker", Flicker),
    ];

    [Description("Film the picture lies on")] public FilmGauge Gauge { get; init; } = FilmGauge.Super35;

    [Description("Film whose layers a scratch cuts through")] public FilmStock Stock { get; init; } = FilmStock.Vision2383;

    [Description("Whether the marks lie on the negative the picture was printed from, where dust prints white")] public bool Negative { get; init; }

    [Description("Light that reached the film past the lens")] public Seq<LightLeak> Leaks { get; init; }

    [Description("Film that sticks in the gate. The picture stands, and creeps on where the wear has a gate")] public Option<FilmStop> Stop { get; init; }

    [Description("Where scattered marks fall. A mask keeps a face clean of them")] public Coverage Marked { get; init; } = Coverage.Whole;

    [Description("Number the first frame of the shot has on the strip")] public int First { get; init; }

    public EffectClock Clock { get; init; } = EffectClock.Default;

    public int Seed { get; init; }

    public bool Idle => Leaks.IsEmpty && Stop.IsNone && Wear.Gate.IsNone && !Wear.Wears;

    public EffectNeeds Needs => EffectNeeds.FromSettings(this) + Gauge.Needs(Clock, Stop) + new EffectNeeds { Images = Wear.Drawings };

    public Option<EffectReach> Reach(EffectContext context)
        => from reads in context.Reads
           from places in Marked.Reach(context)
           from passes in FilmRun.Of(context, Clock.At(context).Held, context.Seeded(Seed), [], None).Bind(run => reads(new FilmWearFilter(this, run, context.Working))).ToOption()
           select passes + places;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => from scene in Gauge.Scene(input, context, Clock, Stop)
           from guide in Marked.Plane(scene.Input, scene.Context)
           from run in FilmRun.Of(context, Clock.At(context).Held, context.Seeded(Seed), Wear.Drawings, guide)
           select Some<EffectResult>(context.Encoded(new Picture.Filtered(scene.Context.Decoded(scene.Input), new FilmWearFilter(this, run, context.Working))));
}

[Description("A finished picture as worn film shows it")]
public sealed record FilmWearFilter(WornFilm Film, FilmRun Run, Gamut Working) : ImageFilter;
