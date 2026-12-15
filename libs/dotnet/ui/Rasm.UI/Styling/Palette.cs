using Rasm.UI.Editing.Values;
using Wacton.Unicolour;

namespace Rasm.UI.Styling;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Palette(Unicolour Ground, Unicolour Ink, Unicolour Accent) {
    public Option<Hue> Changed { get; init; }
    public Hue Good { get; init; } = new(150d);
    public Hue Warning { get; init; } = new(64d);
    public Hue Failed { get; init; } = new(29d);
    public (double Strong, double Soft, double Mark) Contrast { get; init; } = (7d, 4.5d, 3d);
    public (double Strong, double Soft, double Mark) MoreContrast { get; init; } = (10d, 7d, 4.5d);
    public double Distinction { get; init; } = 0.02d;
    public (int Rest, int Hover, int Press) Fills { get; init; } = (2, 4, 6);
    public Fraction Faint { get; init; } = new(0.38f);
    public Configuration Gamut { get; init; } = Configuration.Default;

    public bool Dark => Ground.Oklch.L < Ink.Oklch.L;
}

public readonly record struct Hue(double Degrees);

[SmartEnum]
public sealed partial class PaletteHue {
    public static readonly PaletteHue Accent = new(), Changed = new(), Good = new(), Warning = new(), Failed = new();
}

[SmartEnum]
public sealed partial class Ink {
    public static readonly Ink Strong = new(), Soft = new(), Mark = new(), Faint = new();
}
