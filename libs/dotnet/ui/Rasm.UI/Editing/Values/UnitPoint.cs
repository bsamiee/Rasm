using System.Numerics;

namespace Rasm.UI.Editing.Values;

// --- [MODELS] --------------------------------------------------------------------------

public readonly record struct UnitPoint(Fraction X, Fraction Y) {
    public static UnitPoint Start { get; } = new(Fraction.MinValue, Fraction.MinValue);
    public static UnitPoint Center { get; } = new(Fraction.Half, Fraction.Half);
    public static UnitPoint Bottom { get; } = new(Fraction.Half, Fraction.MaxValue);

    public Vector2 Vector => new((float)X, (float)Y);
}
