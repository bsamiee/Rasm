using System.Numerics;

namespace Rasm.Editing.Values;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly record struct UnitPoint(Fraction X, Fraction Y) : IInterpolated<UnitPoint> {
    public static UnitPoint Start { get; } = new(Fraction.MinValue, Fraction.MinValue);
    public static UnitPoint Center { get; } = new(Fraction.Half, Fraction.Half);
    public static UnitPoint Top { get; } = new(Fraction.Half, Fraction.MinValue);
    public static UnitPoint Bottom { get; } = new(Fraction.Half, Fraction.MaxValue);
    public static UnitPoint Leading { get; } = new(Fraction.MinValue, Fraction.Half);
    public static UnitPoint Trailing { get; } = new(Fraction.MaxValue, Fraction.Half);
    public static UnitPoint TopTrailing { get; } = new(Fraction.MaxValue, Fraction.MinValue);
    public static UnitPoint BottomLeading { get; } = new(Fraction.MinValue, Fraction.MaxValue);
    public static UnitPoint BottomTrailing { get; } = new(Fraction.MaxValue, Fraction.MaxValue);

    public Vector2 Vector => new((float)X, (float)Y);

    public Option<UnitPoint> Toward(UnitPoint to, float progress)
        => float.IsFinite(progress) ? Some(Interpolate(to, progress)) : None;

    internal UnitPoint Interpolate(UnitPoint to, double progress) => new(X.Interpolate(to.X, progress), Y.Interpolate(to.Y, progress));

    public float Distance(UnitPoint to) => Vector2.Distance(Vector, to.Vector);

    public static UnitPoint Clamped(Vector2 point) => new(Fraction.Clamped(point.X), Fraction.Clamped(point.Y));
}

public readonly record struct UnitLine(UnitPoint From, UnitPoint To) : IInterpolated<UnitLine> {
    public UnitPoint At(Fraction at) => From.Interpolate(To, at);

    public Option<UnitLine> Toward(UnitLine to, float progress)
        => float.IsFinite(progress) ? Some(new UnitLine(From.Interpolate(to.From, progress), To.Interpolate(to.To, progress))) : None;

    public float Distance(UnitLine to) => float.Hypot(From.Distance(to.From), To.Distance(to.To));
}

public readonly record struct UnitRect(UnitPoint Low, UnitPoint High) : IInterpolated<UnitRect> {
    public static UnitRect Unit { get; } = new(UnitPoint.Start, UnitPoint.BottomTrailing);

    public UnitPoint Center => At(UnitPoint.Center);

    public UnitPoint At(UnitPoint anchor) => new(Low.X.Interpolate(High.X, anchor.X), Low.Y.Interpolate(High.Y, anchor.Y));

    public UnitRect Centered(UnitPoint center) {
        Vector2 extent = Vector2.Abs(High.Vector - Low.Vector);
        Vector2 start = Vector2.Clamp(center.Vector - extent / 2f, Vector2.Zero, Vector2.One - extent);
        return new(UnitPoint.Clamped(start), UnitPoint.Clamped(start + extent));
    }

    public Option<UnitRect> Toward(UnitRect to, float progress)
        => float.IsFinite(progress) ? Some(new UnitRect(Low.Interpolate(to.Low, progress), High.Interpolate(to.High, progress))) : None;

    public float Distance(UnitRect to) => float.Hypot(Low.Distance(to.Low), High.Distance(to.High));
}
