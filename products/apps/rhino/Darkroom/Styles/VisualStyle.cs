using System.ComponentModel.DataAnnotations;
using System.Drawing;
using Rasm.RhinoCommon.Display.Modes;
using Wacton.Unicolour;

namespace Darkroom.Styles;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record StyleShadow([property: Range(0, 100)] int Strength, [property: Range(0d, 16d)] double Softness);

internal sealed record StyleProfile(
    bool Technical,
    bool Painted,
    bool Halftone,
    bool DocumentSections,
    bool LockedGhost);

internal sealed record VisualStyle(string Name, Guid Basis, ViewportStyle Style) {
    public Option<Guid> Identity { get; init; }
    public Option<DisplayModeBasis> Inheritance { get; init; }
    public bool LinkAmbient { get; init; }

    internal DisplayModeDefinition Mode => new(Name, Basis) { Basis = Inheritance, Style = Style, Identity = Identity, InMenu = Identity.IsSome };

    // --- [READING]

    internal static IO<VisualStyle> Registered(Guid id, string name)
        => DisplayModes.Style(id).Map(style => new VisualStyle(name, id, style) { Inheritance = Some(DisplayModeBasis.Registered) });

    // --- [STYLING]

    internal VisualStyle Styled(ViewportStyle style) => this with { Style = Style + style };

    internal StyleProfile Profile(bool isTechnical)
        => new(isTechnical, Style.Painting.Enabled == Some(value: true), Style.ParallelLines.Enabled == Some(value: true),
            Style.Section.FromObjects == Some(value: true), Style.Locked.Ghost == Some(value: true));

    // --- [COLOR]

    internal static Unicolour Read(Color color) => new(ColourSpace.Rgb255, color.R, color.G, color.B);

    internal static Color Drawing(Unicolour color) {
        Rgb255 rgb = color.Rgb.Byte255.Clipped;
        return Color.FromArgb(rgb.R, rgb.G, rgb.B);
    }
}
