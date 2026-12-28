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

public sealed partial record FilmMarks {
    public Seq<FilmPoint> Points { get; init; }

    public FilmMarks Times(float share) => this with { Density = share * Density };
}

public sealed partial record FilmContact {
    internal bool Fades => FadingCyan > 0f || FadingMagenta > 0f || FadingYellow > 0f;
}

public sealed partial record FilmStop {
    public NodaTime.Duration Stood(NodaTime.Duration time)
        => NodaTime.Duration.FromSeconds(FilmTypes.imaging_film_stood(new imaging_film_stop { start = (float)Start.TotalSeconds, length = (float)Length.TotalSeconds }, time.TotalSeconds));
}

public sealed partial record FilmGauge {
    internal bool Runs => Rate != Frequency.Zero;

    internal int Shown(NodaTime.Duration running) => FilmTypes.imaging_film_frame_index(new imaging_film_gauge { rate = (float)Rate.Hertz }, running.TotalSeconds);

    internal EffectNeeds Needs(EffectClock clock, Option<FilmStop> stop) => clock.Needs + new EffectNeeds { Time = stop.IsSome, Shot = stop.IsSome || Runs };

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
        .. FilmMarks.Presets.Filter(static preset => preset.Value.Seepage.Reach > UnitsNet.Length.Zero || preset.Value.Misalignment != UnitsNet.Length.Zero)
            .Map(static preset => preset.Map(static marks => new FilmWear { Marks = [marks] })),
    ];

    static Seq<(string Name, FilmWear Value)> INamedValues<FilmWear>.NamedValues => Presets.Map(static preset => (preset.Title, preset.Value));

    static Option<string> INamedValues<FilmWear>.Described(FilmWear value) => value is { Gate.IsNone: true, Wears: false } ? nameof(None) : None;

    public FilmDamage Damage { get; init; } = FilmDamage.Default;

    public Option<FilmGate> Gate { get; init; }

    public Seq<FilmMarks> Marks { get; init; }

    public Seq<string> Drawings { get; init; }

    public Seq<FilmEvent> Events { get; init; }

    public bool Wears
        => Damage is not { FadingCyan: 0f, FadingMagenta: 0f, FadingYellow: 0f, Stain: 0f, Unevenness: 0f, Contact.Fades: false }
            || Marks.Exists(marks => marks.Place is FilmPlace.Strip && (marks.Misalignment != UnitsNet.Length.Zero || marks is { Density: 0f, Gained: 0f }
                || (Damage.Marking.Amount > 0f && (marks.Density > 0f || Damage.Marking.Runs > 0))));
}

public sealed record FilmRun(
    PixelExtent Extent,
    NodaTime.Duration Time) {
    public uint Reel { get; init; }

    public Point Origin { get; init; }

    public Seq<Picture> Drawings { get; init; }

    public Option<Picture> Guide { get; init; }

    internal static Fin<FilmRun> Of(EffectContext context, NodaTime.Duration time, HashSeed seed, Seq<string> drawings, Option<Picture> guide)
        => from files in drawings.Traverse(context.Image).As()
           select new FilmRun(context.Canvas, time) {
               Reel = unchecked((uint)seed.Seed) ^ seed.Stream,
               Origin = context.Origin,
               Drawings = files.Map(file => Fitted(Picture.Of(file, ColorEncoding.Linear(context.Working)).Straight, file.Extent, files[0].Extent)).Strict(),
               Guide = guide,
           };

    private static Picture Fitted(Picture drawing, PixelExtent held, PixelExtent wanted) => held == wanted ? drawing : new Picture.Filtered(drawing, new ImageFilter.Scale(wanted, Resampling.Linear));
}

public sealed record WornFilm(FilmWear Wear) : IEffect<WornFilm> {
    public static WornFilm Default { get; } = new(FilmWear.Default);
    public static WornFilm Flicker { get; } = new(new FilmWear {
        Gate = FilmGate.Camera with { WeaveAcross = UnitsNet.Length.Zero, WeaveAlong = UnitsNet.Length.Zero, Jump = UnitsNet.Length.Zero, Flicker = 0.03f, Flutter = Frequency.FromHertz(12) },
    });
    public static WornFilm Leaking { get; } = new(new FilmWear()) { Leaks = [LightLeak.CameraBack] };

    public static Seq<Preset<WornFilm>> Presets { get; } = [
        .. FilmWear.Presets.Map(static preset => preset.Map(static wear => new WornFilm(wear))),
        .. LightLeak.Presets.Map(static preset => preset.Map(static leak => Leaking with { Leaks = [leak] })),
        new("flicker", "Flicker", Flicker),
    ];

    public FilmGauge Gauge { get; init; } = FilmGauge.Super35;

    public FilmStock Stock { get; init; } = FilmStock.Vision2383;

    public bool Negative { get; init; }

    public Seq<LightLeak> Leaks { get; init; }

    public Option<FilmStop> Stop { get; init; }

    public Coverage Marked { get; init; } = Coverage.Whole;

    public int First { get; init; }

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

public sealed record FilmWearFilter(WornFilm Film, FilmRun Run, Gamut Working) : ImageFilter;
