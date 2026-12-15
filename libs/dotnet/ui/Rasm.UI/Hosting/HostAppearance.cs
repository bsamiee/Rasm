using Rasm.UI.Editing.Quantities;
using Rasm.UI.Styling;
using Rasm.UI.Typography;

namespace Rasm.UI.Hosting;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class DisplayChoice {
    public static readonly DisplayChoice MoreContrast = new(), LessTransparency = new(), LessMotion = new(), WithoutColor = new();
}

public sealed record HostAppearance(Palette Palette, TextFace Face, float TextSize, float ControlHeight, float ControlCorner, QuantityFormat Format) {
    public HashSet<DisplayChoice> Choices { get; init; }
    public float Headroom { get; init; } = 1f;
    public TextFace CodeFace { get; init; } = TextFace.Tabular;
}
