namespace Rasm.UI.Interfaces;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class Emphasis {
    public static readonly Emphasis Standard = new(), Primary = new(), Destructive = new();
}
