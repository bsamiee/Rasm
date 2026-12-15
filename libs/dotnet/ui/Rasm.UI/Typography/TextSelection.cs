namespace Rasm.UI.Typography;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record TextSelection(string Text, int Anchor, int Focus) {
    public Option<(int Start, int End)> Marked { get; init; }

    public (int Start, int End) Range => (int.Clamp(int.Min(Anchor, Focus), 0, Text.Length), int.Clamp(int.Max(Anchor, Focus), 0, Text.Length));

    public string Selected => Text[Range.Start..Range.End];

    public TextSelection Inserted(string text) => Replaced(text, text.Length, None);

    public TextSelection Composed(string marked, int caret) => Replaced(marked, int.Clamp(caret, 0, marked.Length), marked.Length is 0 ? None : Some(marked.Length));

    private TextSelection Replaced(string text, int caret, Option<int> marked) {
        (int start, int end) = Marked.IfNone(Range);
        return new TextSelection(string.Concat(Text.AsSpan(..start), text, Text.AsSpan(end..)), start + caret, start + caret) { Marked = marked.Map(length => (start, start + length)) };
    }
}
