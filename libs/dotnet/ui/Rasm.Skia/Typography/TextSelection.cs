namespace Rasm.Skia.Typography;

// --- [TYPES] ---------------------------------------------------------------------------

public enum CaretAffinity {
    Leading,
    Trailing,
}

public enum ImeClauseRole {
    Input,
    Converted,
    TargetConverted,
}

public sealed record ImeClause(int Start, int End, ImeClauseRole Role);

public sealed record TextSelection(string Text, int Anchor, int Focus) {
    public Option<(int Start, int End)> Marked { get; init; }
    public CaretAffinity Affinity { get; init; } = CaretAffinity.Leading;
    public Seq<ImeClause> Clauses { get; init; }

    public TextSelection(string text) : this(text, text.Length, text.Length) { }

    public (int Start, int End) Range => ClampRange(Text, Anchor, Focus);

    public bool HasSelection => Range is var (start, end) && start < end;

    public bool HasMarkedText => Marked.Exists(static range => range.Start < range.End);

    public int Length => Text.Length;

    public string Selected => Text[Range.Start..Range.End];

    public Option<int> Caret => Range is var (start, end) && start == end ? Some(start) : None;

    internal static int ClampUtf16(string text, int index, bool forward = false) {
        int clamped = int.Clamp(index, 0, text.Length);
        return clamped > 0 && clamped < text.Length && char.IsSurrogatePair(text[clamped - 1], text[clamped])
            ? forward ? clamped + 1 : clamped - 1
            : clamped;
    }

    internal static (int Start, int End) ClampRange(string text, int first, int second) {
        int start = ClampUtf16(text, int.Min(first, second));
        return (start, first == second ? start : ClampUtf16(text, int.Max(first, second), forward: true));
    }

    public Option<ImeClause> ClauseAt(int offset) => Clauses.Find(clause => offset >= clause.Start && offset < clause.End);

    public TextSelection WithCaret(int offset, CaretAffinity affinity = CaretAffinity.Leading) => WithRange(offset, offset, affinity);

    public TextSelection WithRange(int anchor, int focus, CaretAffinity affinity = CaretAffinity.Leading)
        => new(Text, ClampUtf16(Text, anchor), ClampUtf16(Text, focus)) { Affinity = affinity };

    internal TextSelection WithGraphemeRange(int anchor, int focus, Option<CaretAffinity> affinity = default, Option<Typeset> typeset = default) {
        (int first, int last) = (int.Clamp(int.Min(anchor, focus), 0, Length), int.Clamp(int.Max(anchor, focus), 0, Length));
        bool reversed = anchor > focus && first < last;
        (int low, int high) = (first, last);
        if ((first > 0 && first < Length) || (last > 0 && last < Length)) {
            Seq<int> boundaries = TextSource.Graphemes(Text, typeset);
            low = TextSource.GraphemeAt(boundaries, first);
            high = first == last ? low : TextSource.GraphemeAt(boundaries, last, after: true);
        }

        int end = reversed ? low : high;
        return new TextSelection(Text, reversed ? high : low, end) {
            Affinity = affinity.IfNone(end is 0 || reversed ? CaretAffinity.Leading : CaretAffinity.Trailing),
        };
    }

    public TextSelection Unmarked() => Marked.IsSome || !Clauses.IsEmpty ? this with { Marked = None, Clauses = [] } : this;

    public TextSelection Inserted(string text) => Replaced(new TextSelection(text), None, marking: false);

    public TextSelection Composed(string marked, int caret) => Replaced(new TextSelection(marked, caret, caret), None, marking: true);

    internal TextSelection Replaced(TextSelection inserted, Option<(int Start, int End)> replaced, bool marking) {
        (int start, int end) = (replaced || Marked).Map(range => ClampRange(Text, range.Start, range.End)).IfNone(() => Range);
        int limit = start + inserted.Length;
        bool marked = marking && start < limit;
        Seq<ImeClause> clauses = !marked ? [] : inserted.Clauses.Choose(clause => {
            (int low, int high) = ClampRange(inserted.Text, clause.Start, clause.End);
            return low < high ? Some(new ImeClause(start + low, start + high, clause.Role)) : None;
        }).Strict();
        return inserted with {
            Text = string.Concat(Text.AsSpan(..start), inserted.Text, Text.AsSpan(end..)),
            Anchor = start + ClampUtf16(inserted.Text, inserted.Anchor),
            Focus = start + ClampUtf16(inserted.Text, inserted.Focus),
            Marked = marked ? Some((start, limit)) : None,
            Clauses = marked && clauses.IsEmpty ? [new ImeClause(start, limit, ImeClauseRole.Input)] : clauses,
        };
    }
}
