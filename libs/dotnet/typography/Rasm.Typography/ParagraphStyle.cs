namespace Rasm.Typography;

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
    public float Truncation { get; init => field = float.MinNumber(1f, float.MaxNumber(0f, value)); } = 1f;
}
