using System.Numerics;

namespace Rasm.UI.Editing.Values;

// --- [MODELS] --------------------------------------------------------------------------

public readonly record struct UnitPoint(Fraction X, Fraction Y) {
    public static UnitPoint Start { get; } = new(Fraction.MinValue, Fraction.MinValue);
    public static UnitPoint Center { get; } = new(Fraction.Half, Fraction.Half);
    public static UnitPoint Top { get; } = new(Fraction.Half, Fraction.MinValue);
    public static UnitPoint Bottom { get; } = new(Fraction.Half, Fraction.MaxValue);

    public Vector2 Vector => new((float)X, (float)Y);
}

public readonly record struct UnitLine(UnitPoint From, UnitPoint To);

public readonly record struct UnitRect(UnitPoint Low, UnitPoint High);
