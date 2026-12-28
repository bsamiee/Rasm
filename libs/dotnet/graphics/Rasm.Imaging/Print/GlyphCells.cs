using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Wacton.Unicolour;
using Wacton.Unicolour.Datasets;

namespace Rasm.Imaging.Print;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum<string>]
public sealed partial class GlyphColoring {
    public static readonly GlyphColoring Input = new("input");
    public static readonly GlyphColoring Text = new("text");
    public static readonly GlyphColoring PerCell = new("per-cell");
}

public sealed record GlyphCells(
    [property: Description("Graphemes drawn, each cell taking the one whose rank by ink matches its brightness")] string Characters,
    [property: Description("Side of each glyph cell")] ShortSideLength Size,
    GlyphColoring Coloring,
    [property: Description("Glyph color under text coloring")] Unicolour Text,
    [property: Description("Color behind each glyph")] Unicolour Background,
    [property: Description("0 draws gray glyphs under per-cell coloring, 1 glyphs of fully random color")] float Saturation,
    [property: Description("Span of the random shift of each cell's brightness before it picks a glyph")] float Jitter,
    int Seed) : IEffect<GlyphCells>, IDomains<GlyphCells> {
    public static Seq<DomainRule<GlyphCells>> Domains { get; } = [
        DomainRule.Of(static (GlyphCells state) => state.Size, static _ => Scale.Free with { Usual = Some((0.01d, 0.08d)) }),
        DomainRule.Of(static (GlyphCells state) => state.Saturation, static _ => Scale.Percent),
        DomainRule.Of(static (GlyphCells state) => state.Jitter, static _ => Scale.Free.Above(0d) with { Usual = Some((0d, 1d)) }),
        DomainRule.Of(static (GlyphCells state) => state.FollowEdges, static _ => Scale.Percent),
    ];

    public static GlyphCells Default { get; } =
        new(" .:-=+*#%@", ShortSideLength.Create(1f / 29f), GlyphColoring.Input, Css.White, new Unicolour(ColourSpace.Rgb, 0d, 0d, 0d, 0.65d), 1f, 0f, 0) {
            Aspect = Some(Factor.Unit),
        };

    [Description("PostScript name of an installed font face. Leave unset for the host's monospaced font")]
    public Option<string> Font { get; init; }

    [Description("Ratio of glyph cell width to height, and none uses the font's advance and line height")]
    public Option<Factor> Aspect { get; init; }

    [Range(0f, 1f)]
    [Description("Share of the local edge angle by which the characters rotate")]
    public float FollowEdges { get; init; }

    public static GlyphCells Binary { get; } = Default with { Characters = " 01" };
    public static GlyphCells Numbers { get; } = Default with { Characters = " 0123456789" };
    public static GlyphCells Arithmetic { get; } = Default with { Characters = " +-*/=<>^%" };
    public static GlyphCells Latin { get; } = Default with { Characters = " ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz" };
    public static GlyphCells Mixed { get; } = Default with { Characters = " .:-=+*#%@01xX" };

    public EffectClock Clock { get; init; } = EffectClock.Default with { Hold = Hold.Create(NodaTime.Duration.FromSeconds(0.25d)) };

    public EffectNeeds Needs => Jitter is 0f && Coloring != GlyphColoring.PerCell ? EffectNeeds.None : Clock.Reseeding;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => from valid in Fault.Unless(
               FollowEdges is >= 0f and <= 1f && Saturation is >= 0f and <= 1f && Jitter is >= 0f and < float.PositiveInfinity,
               ImagingReason.Range, (FollowEdges, Saturation, Jitter))
           from glyphs in Tiling.Glyphs.Validated(Characters, Size.Pixels(context.Canvas), Font)
           select Some(context.Replacement(new Tiling.GlyphTiles(
               input, glyphs, Coloring, Saturation, Jitter, Text, Background, context.Encoding, HashSeed.Of<GlyphCells>(Seed, Clock.At(context).Period)) {
               FollowEdges = FollowEdges, Aspect = Aspect.Map(static aspect => (float)aspect),
           }));
}
