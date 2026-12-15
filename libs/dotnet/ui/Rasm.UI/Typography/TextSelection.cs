namespace Rasm.UI.Typography;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record TextSelection(string Text, int Anchor, int Focus) {
    public Option<(int Start, int End)> Marked { get; init; }

    public (int Start, int End) Range => (int.Clamp(int.Min(Anchor, Focus), 0, Text.Length), int.Clamp(int.Max(Anchor, Focus), 0, Text.Length));

    public string Selected => Text[Range.Start..Range.End];

    public TextSelection Inserted(string text) => Replaced(Marked.IfNone(Range), text);

    public TextSelection Composed(string marked, int caret) => Marking(Marked.IfNone(Range), marked, int.Clamp(caret, 0, marked.Length));

    private TextSelection Replaced((int Start, int End) span, string text)
        => new(string.Concat(Text.AsSpan(..span.Start), text, Text.AsSpan(span.End..)), span.Start + text.Length, span.Start + text.Length);

    private TextSelection Marking((int Start, int End) span, string marked, int caret)
        => Replaced(span, marked) with {
            Anchor = span.Start + caret,
            Focus = span.Start + caret,
            Marked = marked switch {
                { Length: 0 } => Option<(int Start, int End)>.None,
                _ => Some((span.Start, span.Start + marked.Length)),
            },
        };
}
