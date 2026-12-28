using Rasm.Editing.Values;

namespace Rasm.Skia.Typography;

// --- [TYPES] ---------------------------------------------------------------------------

public enum TextAlignment {
    Auto,
    Left,
    Center,
    Right,
    Justified,
}

public enum TextDirection {
    Auto,
    LeftToRight,
    RightToLeft,
}

public sealed record ParagraphStyle {
    public TextAlignment Alignment { get; init; }
    public Option<int> MaxLines { get; init; }
    public Option<float> MaxHeight { get; init; }
    public Fraction Truncation { get; init; } = Fraction.MaxValue;
}
