using System.ComponentModel.DataAnnotations;
using System.Drawing;
using Rasm.Editing.Properties;
using Rasm.RhinoCommon.Documents.Host;

namespace Rasm.RhinoCommon.Display.Modes;

// --- [TYPES] ---------------------------------------------------------------------------

public enum PaintingMedium {
    Watercolor,
    Oil,
    Charcoal,
    Pastel,
}

public enum PaintingTone {
    Off,
    Sepia,
    Newsprint,
    Vintage,
}

public sealed record WatercolorPainting {
    public Option<Color> SkyTop { get; init => field = value.Unnamed(); }
    public Option<Color> SkyBottom { get; init => field = value.Unnamed(); }
    [Range(0d, 2d)] public Option<float> Pigment { get; init; }
    public Option<float> WashSteps { get; init; }
    [Range(0d, 2d)] public Option<float> Bleed { get; init; }
    [Range(0d, 2d)] public Option<float> Texture { get; init; }
    public Option<float> PencilLines { get; init; }
    [Range(0d, 2d)] public Option<float> LineStrength { get; init; }
    [Range(0d, 2d)] public Option<float> Paper { get; init; }
    public Option<float> Splatter { get; init; }
    public Option<float> SplatterReach { get; init; }
    public Option<float> Deckle { get; init; }
    public Option<float> Background { get; init; }
    [Range(0d, 2d)] public Option<float> Looseness { get; init; }
}

public sealed record OilPainting {
    [Range(0d, 2d)] public Option<float> Brush { get; init; }
    public Option<float> Impasto { get; init; }
    public Option<float> Bristle { get; init; }
    [Range(0d, 2d)] public Option<float> Looseness { get; init; }
    public Option<float> Richness { get; init; }
    [Range(0d, 2d)] public Option<float> Detail { get; init; }
    [Range(0d, 2d)] public Option<float> Canvas { get; init; }
}

public sealed record CharcoalPainting {
    [Range(0d, 2d)] public Option<float> Hatching { get; init; }
    [Range(0d, 2d)] public Option<float> Smudge { get; init; }
    [Range(0d, 2d)] public Option<float> Lines { get; init; }
    [Range(0d, 2d)] public Option<float> Paper { get; init; }
    [Range(0d, 2d)] public Option<float> Texture { get; init; }
}

public sealed record PastelPainting {
    [Range(0d, 2d)] public Option<float> Looseness { get; init; }
    [Range(0d, 2d)] public Option<float> Paper { get; init; }
    [Range(0d, 2d)] public Option<float> Texture { get; init; }
}

public sealed record PaintingTreatment {
    public Option<Color> Color { get; init => field = value.Unnamed(); }
    public Option<Color> BurnFill { get; init => field = value.Unnamed(); }
    public Option<float> Thickness { get; init; }
    public Option<float> Weight { get; init; }
    public Option<float> Levels { get; init; }
    public Option<float> Intensity { get; init; }
    public Option<float> Bleed { get; init; }
    public Option<float> ColorAdjust { get; init; }
    public Option<float> ColorMag { get; init; }
    public Option<float> BurnStrength { get; init; }
    public Option<float> BurnGlow { get; init; }
    public Option<float> Threshold { get; init; }
    public Option<float> ToneStrength { get; init; }
    public Option<float> Contrast { get; init; }
    public Option<float> Saturation { get; init; }
    public Option<float> Brightness { get; init; }
    public Option<float> ComicHatching { get; init; }
    public Option<float> ComicGrit { get; init; }
    public Option<float> ComicSketch { get; init; }
    public Option<float> ComicShade { get; init; }
    public Option<float> ComicSky { get; init; }
}

public sealed record ViewportPainting {
    private static readonly Option<string> s_section = "Objects";
    private static readonly ModeKey s_enabled = new(s_section, "StylizeEnabled");
    private static readonly ModeKey s_medium = new(s_section, "PaintMedium");
    private static readonly ModeKey s_tone = new(s_section, "StylizeTone");
    private static readonly ModeKey s_toneFirst = new(s_section, "StylizeToneFirst");
    private static readonly ModeKey s_burnOnly = new(s_section, "StylizeBurnOnly");
    private static readonly ModeKey s_styles = new(s_section, "StylizeStyles");

    public Option<bool> Enabled { get; init; }
    public Option<PaintingMedium> Medium { get; init; }
    public Option<PaintingTone> Tone { get; init; }
    public Option<bool> ToneBeforePaint { get; init; }
    public Option<bool> Details { get; init; }
    public Option<bool> Outlines { get; init; }
    public Option<bool> Color { get; init; }
    public Option<bool> Bands { get; init; }
    public Option<bool> Grayscale { get; init; }
    public Option<bool> Tinted { get; init; }
    public Option<bool> Paint { get; init; }
    public Option<bool> Ink { get; init; }
    public Option<bool> Burn { get; init; }
    public Option<bool> BurnOnly { get; init; }
    public Option<bool> Comic { get; init; }
    public PaintingTreatment Treatment { get; init; } = new();
    public WatercolorPainting Watercolor { get; init; } = new();
    public OilPainting Oil { get; init; } = new();
    public CharcoalPainting Charcoal { get; init; } = new();
    public PastelPainting Pastel { get; init; } = new();

    private static readonly Seq<(int Bit, Func<ViewportPainting, Option<bool>> Held, Func<ViewportPainting, Option<bool>, ViewportPainting> With)> s_features = [
        (1, static paint => paint.Details, static (paint, on) => paint with { Details = on }),
        (1 << 1, static paint => paint.Outlines, static (paint, on) => paint with { Outlines = on }),
        (1 << 2, static paint => paint.Color, static (paint, on) => paint with { Color = on }),
        (1 << 8, static paint => paint.Bands, static (paint, on) => paint with { Bands = on }),
        (1 << 9, static paint => paint.Grayscale, static (paint, on) => paint with { Grayscale = on }),
        (1 << 10, static paint => paint.Tinted, static (paint, on) => paint with { Tinted = on }),
        (1 << 12, static paint => paint.Paint, static (paint, on) => paint with { Paint = on }),
        (1 << 13, static paint => paint.Ink, static (paint, on) => paint with { Ink = on }),
        (1 << 14, static paint => paint.Burn, static (paint, on) => paint with { Burn = on }),
        (1 << 15, static paint => paint.Comic, static (paint, on) => paint with { Comic = on }),
    ];

    internal static ViewportPainting Read(ModeTable rows) {
        Option<int> styles = rows.Rows.Find(s_styles).Bind(ModeValue.Number<int>);
        return s_features.Fold(new ViewportPainting {
            Enabled = rows.Rows.Find(s_enabled).Bind(ModeValue.ReadFlag), Medium = rows.Rows.Find(s_medium).Bind(ModeValue.Choice<PaintingMedium>),
            Tone = rows.Rows.Find(s_tone).Bind(ModeValue.Choice<PaintingTone>), ToneBeforePaint = rows.Rows.Find(s_toneFirst).Bind(ModeValue.ReadFlag),
            BurnOnly = rows.Rows.Find(s_burnOnly).Bind(ModeValue.ReadFlag), Treatment = Read<PaintingTreatment>("Stylize", rows),
            Watercolor = Read<WatercolorPainting>("WC", rows), Oil = Read<OilPainting>(nameof(Oil), rows),
            Charcoal = Read<CharcoalPainting>(nameof(Charcoal), rows), Pastel = Read<PastelPainting>(nameof(Pastel), rows),
        }, (paint, feature) => feature.With(paint, styles.Map(held => (held & feature.Bit) is not 0)));
    }

    internal ViewportPainting Implied() => this with { Paint = Paint || Medium.Map(static _ => true) };

    internal HashMap<ModeKey, ModeValue> Rows() {
        Seq<(int Bit, Func<ViewportPainting, Option<bool>> Held, Func<ViewportPainting, Option<bool>, ViewportPainting> With)> stated =
            s_features.Filter(feature => feature.Held(this).IsSome).Strict();
        return toHashMap(Seq(
                Enabled.Map(static on => (s_enabled, (ModeValue)new ModeValue.Flag(on))), BurnOnly.Map(static on => (s_burnOnly, (ModeValue)new ModeValue.Flag(on))),
                ToneBeforePaint.Map(static on => (s_toneFirst, (ModeValue)new ModeValue.Flag(on))),
                Medium.Map(static medium => (s_medium, (ModeValue)new ModeValue.Whole((int)medium))), Tone.Map(static tone => (s_tone, (ModeValue)new ModeValue.Whole((int)tone))),
                Conversions.Present(!stated.IsEmpty, (s_styles, (ModeValue)new ModeValue.Bits(
                    stated.Filter(feature => feature.Held(this) == Some(value: true)).Sum(static feature => feature.Bit), stated.Sum(static feature => feature.Bit)))))
            .Somes() + Rows("Stylize", Treatment) + Rows("WC", Watercolor) + Rows(nameof(Oil), Oil) + Rows(nameof(Charcoal), Charcoal) + Rows(nameof(Pastel), Pastel));
    }

    // --- [CONTROLS]

    private static Seq<(ModeKey Key, Property<T> Field)> Controls<T>(string prefix) where T : notnull
        => Property.Derived<T>().Map(field => (new ModeKey(s_section, $"{prefix}{field.Key.Identifier}"), field));

    private static T Read<T>(string prefix, ModeTable rows) where T : notnull, new()
        => Controls<T>(prefix).Fold(new T(), (held, row) => row.Field switch {
            Property<T, Option<float>> number => Written(number, held, rows.Rows.Find(row.Key).Bind(ModeValue.Number<float>)),
            Property<T, Option<Color>> color => Written(color, held, rows.Rows.Find(row.Key).Bind(ModeValue.ReadColor)),
            _ => held,
        });

    private static T Written<T, TValue>(Property<T, Option<TValue>> field, T held, Option<TValue> value) where T : notnull
        => field.Write.Filter(_ => value.IsSome).Map(write => write(held, value).ThrowIfFail()).IfNone(held);

    private static Seq<(ModeKey, ModeValue)> Rows<T>(string prefix, T held) where T : notnull
        => Controls<T>(prefix).Choose(row => row.Field switch {
            Property<T, Option<float>> number => number.Read(held).Flatten().Map(value => (row.Key, (ModeValue)new ModeValue.Real(value))),
            Property<T, Option<Color>> color => color.Read(held).Flatten().Map(value => (row.Key, (ModeValue)new ModeValue.Colour(value))),
            _ => Option<(ModeKey, ModeValue)>.None,
        });
}
