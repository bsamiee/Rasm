namespace Rasm.UI.Styling;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Metrics(float Control, double Ratio = 1.5d) {
    public double First { get; init; } = 1d / 6d;
    public double Icon { get; init; } = 2d / 3d;
    public double Label { get; init; } = 0.4d;
    public double Compact { get; init; } = 0.8d;
    public HashMap<Gap, float> Stated { get; init; }

    public float this[Gap gap] => Stated.Find(gap).IfNone(() => float.Round((float)(Control * First * double.Pow(Ratio, gap.Step))));
}

[SmartEnum]
public sealed partial class Gap {
    public static readonly Gap Row = new(0), Cell = new(1), Inner = new(2), Float = new(3), Inset = new(4), Group = new(4), Margin = new(5);

    public int Step { get; }
}

public closed record Length {
    public sealed record Gaps(Measure Measure) : Length;

    public sealed record Controls(float Times) : Length;

    public sealed record Icons(float Times) : Length;

    public sealed record Stems(float Times) : Length;

    public sealed record Points(float Value) : Length;

    public static implicit operator Length(Gap gap) => new Gaps(gap);

    public static implicit operator Length(Measure measure) => new Gaps(measure);
}

public sealed record Rounding(float Share) {
    public static Rounding Standard { get; } = new(0.25f);

    public float Most { get; init; } = float.PositiveInfinity;
    public CornerCurve Curve { get; init; } = CornerCurve.Continuous;
}

[SmartEnum]
public sealed partial class CornerCurve {
    public static readonly CornerCurve Circular = new(), Continuous = new();
}
