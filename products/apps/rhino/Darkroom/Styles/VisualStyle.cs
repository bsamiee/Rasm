using Rasm.RhinoCommon.Display.Modes;

namespace Darkroom.Styles;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record VisualStyle(string Name, Guid Basis, ViewportStyle Style) {
    public Option<Guid> Identity { get; init; }
    public Option<DisplayModeBasis> Inheritance { get; init; }
    public bool LinkAmbient { get; init; }

    internal DisplayModeDefinition Mode => new(Name, Basis) { Basis = Inheritance, Style = Style, Identity = Identity, InMenu = Identity.IsSome };

    // --- [READING]

    internal IO<ViewportStyle> Whole => DisplayModes.Preview(Mode, ViewportStyle.Read);

    internal static IO<VisualStyle> Registered(Guid id, string name)
        => DisplayModes.Style(id).Map(style => new VisualStyle(name, id, style) { Inheritance = Some(DisplayModeBasis.Registered) });

    // --- [STYLING]

    internal VisualStyle Styled(ViewportStyle style) => this with { Style = Style + style };
}
