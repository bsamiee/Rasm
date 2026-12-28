using System.ComponentModel;

namespace Rasm.Typography;

// --- [TYPES] ---------------------------------------------------------------------------

public enum TextAlignment {
    Auto,
    Left,
    Center,
    Right,
    End,
    Justified,
    JustifiedAll,
}

public enum TextDirection {
    Auto,
    LeftToRight,
    RightToLeft,
}

public sealed record ParagraphStyle {
    [Description("Auto stands at the start of the line and End at its end, by the direction of the paragraph. JustifiedAll fills the last line and a single line too")]
    public TextAlignment Alignment { get; init; }

    [Description("Share of the added width that lengthens joined letters on a justified line, the rest widening spaces. None widens spaces by half before a letter is lengthened")]
    public Option<float> KashidaShare { get; init => field = value.Map(static share => float.MinNumber(1f, float.MaxNumber(0f, share))); }
    public Option<int> MaxLines { get; init; }
    public Option<float> MaxHeight { get; init; }

    [Description("Place of the ellipsis on a single line that is cut, from 0 at its start to 1 at its end")]
    public float Truncation { get; init => field = float.MinNumber(1f, float.MaxNumber(0f, value)); } = 1f;
}
