using System.ComponentModel.DataAnnotations;
using System.Drawing;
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

    internal ViewportPainting Implied() {
        Option<PaintingMedium> medium = Medium || Stated(Watercolor, PaintingMedium.Watercolor) || Stated(Oil, PaintingMedium.Oil)
            || Stated(Charcoal, PaintingMedium.Charcoal) || Stated(Pastel, PaintingMedium.Pastel);
        return this with {
            Enabled = Enabled || Conversions.Present(this != new ViewportPainting(), value: true),
            Medium = medium,
            Paint = Paint || medium.Map(static _ => true),
        };

        static Option<PaintingMedium> Stated<T>(T controls, PaintingMedium medium) where T : notnull, new() => Conversions.Present(!controls.Equals(new T()), medium);
    }
}
