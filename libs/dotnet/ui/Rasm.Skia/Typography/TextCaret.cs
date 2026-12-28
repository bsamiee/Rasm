using SkiaSharp;

namespace Rasm.Skia.Typography;

// --- [TYPES] ---------------------------------------------------------------------------

public enum CaretAffinity {
    Leading,
    Trailing,
}

public sealed record TextCaret(SKRect Primary, Option<SKRect> Secondary, int Line, bool IsRtl, float Baseline);

public sealed record TextHit(int Offset, bool Trailing, CaretAffinity Affinity, int Line) {
    public Option<int> Character { get; init; }

    public bool IsInside => Character.IsSome;
}
