namespace Rasm.UI.Editing.Quantities;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class Gear {
    public static readonly Gear Fine = new(factor: 0.1);
    public static readonly Gear Normal = new(factor: 1d);
    public static readonly Gear Coarse = new(factor: 10d);

    public double Factor { get; }
}
