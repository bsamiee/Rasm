using Rasm.Editing.Quantities;
using Rasm.Skia.Input;
using Rasm.Skia.Styling;
using Rasm.Typography;

namespace Rasm.Skia.Hosting;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record HostAppearance(ColorScheme ColorScheme, TextFace Face, float TextSize, float ControlHeight, float CornerShare, NodaTime.Duration Repeat, QuantityFormat Format, FontCollection Fonts) {
    public HashSet<DisplayChoice> Choices { get; init; }
    public float Headroom { get; init; } = 1f;
    public TextFace CodeFace { get; init; } = TextFace.Tabular;
    public ModifierConvention Modifiers { get; init; } = ModifierConvention.Current;
    public Waits Waits { get; init; } = new();
}

public sealed record Waits {
    public NodaTime.Duration Rest { get; init; } = NodaTime.Duration.FromMilliseconds(700);
    public NodaTime.Duration Chord { get; init; } = NodaTime.Duration.FromSeconds(2);
    public NodaTime.Duration Held { get; init; } = NodaTime.Duration.FromMilliseconds(500);
    public (NodaTime.Duration Least, NodaTime.Duration Each) Reading { get; init; } = (NodaTime.Duration.FromSeconds(3), NodaTime.Duration.FromMilliseconds(60));
}
