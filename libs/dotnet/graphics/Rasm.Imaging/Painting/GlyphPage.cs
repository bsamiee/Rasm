using System.ComponentModel;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Painting;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed partial record GlyphPage : IEffect<GlyphPage> {
    public static Seq<EffectLook<GlyphPage>> Looks => [
        .. Presets.Map(static preset => new EffectLook<GlyphPage>(preset.Key, preset.Value) { Caption = preset.Title }),
        new("Binary", Default with { Characters = " 01" }),
        new("Numbers", Default with { Characters = " 0123456789" }),
        new("Arithmetic", Default with { Characters = " +-*/=<>^%" }),
        new("Latin", Default with { Characters = " ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz" }),
        new("Mixed", Default with { Characters = " .:-=+*#%@01xX" }),
    ];

    [Description("Graphemes the page is set in, a character for each. A cell takes the one with the ink its light asks for")]
    public string Characters { get; init; } = " .:-=+*#%@";

    [Description("PostScript name of an installed font face. Leave unset for the host's monospaced font")]
    public Option<string> Font { get; init; }

    [Description("Whether cells are as wide as the font spaces its characters, in place of the stated proportion")]
    public bool FontSpacing { get; init; }

    [Description("Time that draws new characters and colors for the cells")]
    public EffectClock Clock { get; init; } = EffectClock.Default with { Hold = Hold.Create(NodaTime.Duration.FromSeconds(0.25d)) };

    public EffectNeeds Needs => Jitter is 0f && Coloring is not GlyphColoring.PerCell ? EffectNeeds.None : Clock.Reseeding;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => from sheet in Tiling.Glyphs.Validated(Characters, Size.Pixels(context.Canvas), Font)
           select Some(context.Replacement(new Tiling.Typeset(input, this, sheet, context.Seeded(Seed, Clock.At(context).Period), context.Working)));
}
