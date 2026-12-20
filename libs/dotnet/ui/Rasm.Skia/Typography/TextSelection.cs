namespace Rasm.Skia.Typography;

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
    public TextSelection(string text) : this(text, text.Length, text.Length) { }

    public Option<(int Start, int End)> Marked { get; init; }
    public CaretAffinity Affinity { get; init; } = CaretAffinity.Leading;
    public Seq<ImeClause> Clauses { get; init; }

    public (int Start, int End) Range => ClampRange(Text, Anchor, Focus);

    public bool HasSelection => Range is var (start, end) && start < end;

    public bool HasMarkedText => Marked.Exists(static range => range.Start < range.End);

    public int Length => Text.Length;

    internal static int ClampUtf16(string text, int index, bool forward = false) {
        int clamped = int.Clamp(index, 0, text.Length);
        return clamped > 0 && char.IsSurrogatePair(text, clamped - 1)
            ? forward ? clamped + 1 : clamped - 1
            : clamped;
    }

    internal static (int Start, int End) ClampRange(string text, int first, int second)
        => (ClampUtf16(text, int.Min(first, second)), ClampUtf16(text, int.Max(first, second), forward: true));

    public string Selected {
        get {
            (int start, int end) = Range;
            return Text[start..end];
        }
    }

    public Option<int> Caret => Range is var (start, end) && start == end ? Some(start) : None;

    public Option<ImeClause> ClauseAt(int offset) => Clauses.Find(clause => offset >= clause.Start && offset < clause.End);

    public TextSelection WithCaret(int offset, CaretAffinity affinity = CaretAffinity.Leading) {
        int at = ClampUtf16(Text, offset);
        return new(Text, at, at) { Affinity = affinity };
    }

    public TextSelection WithRange(int anchor, int focus, CaretAffinity affinity = CaretAffinity.Leading)
        => new(Text, ClampUtf16(Text, anchor), ClampUtf16(Text, focus)) { Affinity = affinity };

    public TextSelection Unmarked() => Marked.IsSome || !Clauses.IsEmpty ? this with { Marked = None, Clauses = [] } : this;

    public TextSelection Inserted(string text) => Replaced(new TextSelection(text), None, marking: false);

    public TextSelection Composed(string marked, int caret) => Replaced(new TextSelection(marked, caret, caret), None, marking: true);

    internal TextSelection Replaced(TextSelection inserted, Option<(int Start, int End)> replaced, bool marking) {
        (int start, int end) = (replaced || Marked).Map(range => ClampRange(Text, range.Start, range.End)).IfNone(() => Range);
        int limit = start + inserted.Length;
        bool marked = marking && start < limit;
        return inserted with {
            Text = string.Concat(Text.AsSpan(..start), inserted.Text, Text.AsSpan(end..)),
            Anchor = start + ClampUtf16(inserted.Text, inserted.Anchor),
            Focus = start + ClampUtf16(inserted.Text, inserted.Focus),
            Marked = marked ? Some((start, limit)) : None,
            Clauses = (marked, inserted.Clauses) switch {
                (false, _) => [],
                (true, []) => [new ImeClause(start, limit, ImeClauseRole.Input)],
                (true, var clauses) => clauses.Choose(clause => {
                    (int low, int high) = ClampRange(inserted.Text, clause.Start, clause.End);
                    return low < high ? Some(new ImeClause(start + low, start + high, clause.Role)) : None;
                }).Strict(),
            },
        };
    }
}
