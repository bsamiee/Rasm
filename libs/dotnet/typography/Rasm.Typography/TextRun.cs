using System.Globalization;

namespace Rasm.Typography;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record TextRun(string Text, TextFace Face) {
    public Option<CultureInfo> Language { get; init; }
    public Option<int> Group { get; init; }

    public static implicit operator TextRun(string text) => new(text, TextFace.Empty);

    public static implicit operator TextRun((string Text, TextFace Face) run) => new(run.Text, run.Face);
}

public sealed record Passage(FontCollection Fonts, CultureInfo Culture, TextFace Face, Seq<TextRun> Runs, ParagraphStyle Style);
