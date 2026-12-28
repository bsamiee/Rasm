using System.Buffers;
using System.ComponentModel;
using System.Globalization;
using System.Text;
using Meziantou.Framework;
using SkiaSharp;

namespace Rasm.Typography;

// --- [TYPES] ---------------------------------------------------------------------------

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

    public static int Clamp(string text, int index, bool forward = false) {
        int clamped = int.Clamp(index, 0, text.Length);
        return clamped > 0 && clamped < text.Length && char.IsSurrogatePair(text[clamped - 1], text[clamped])
            ? forward ? clamped + 1 : clamped - 1
            : clamped;
    }

    public static (int Start, int End) ClampRange(string text, int first, int second) {
        int start = Clamp(text, int.Min(first, second));
        return (start, first == second ? start : Clamp(text, int.Max(first, second), forward: true));
    }

    public TextSelection WithCaret(int offset, CaretAffinity affinity = CaretAffinity.Leading) => WithRange(offset, offset, affinity);

    public TextSelection WithRange(int anchor, int focus, CaretAffinity affinity = CaretAffinity.Leading)
        => new(Text, Clamp(Text, anchor), Clamp(Text, focus)) { Affinity = affinity };

    public TextSelection WithGraphemeRange(int anchor, int focus, Option<CaretAffinity> affinity = default, Option<TextLayout> layout = default) {
        (int first, int last) = (int.Clamp(int.Min(anchor, focus), 0, Length), int.Clamp(int.Max(anchor, focus), 0, Length));
        bool reversed = anchor > focus && first < last;
        (int low, int high) = (first, last);
        if ((first > 0 && first < Length) || (last > 0 && last < Length)) {
            Seq<int> boundaries = TextLayout.Graphemes(Text, layout);
            low = TextBoundaries.Nearest(boundaries, first);
            high = first == last ? low : TextBoundaries.Nearest(boundaries, last, after: true);
        }

        int end = reversed ? low : high;
        return new TextSelection(Text, reversed ? high : low, end) {
            Affinity = affinity.IfNone(end is 0 || reversed ? CaretAffinity.Leading : CaretAffinity.Trailing),
        };
    }

    public TextSelection Unmarked() => Marked.IsSome || !Clauses.IsEmpty ? this with { Marked = None, Clauses = [] } : this;

    public TextSelection Replaced(TextSelection inserted, Option<(int Start, int End)> replaced, bool marking) {
        (int start, int end) = (replaced || Marked).Map(range => ClampRange(Text, range.Start, range.End)).IfNone(() => Range);
        int limit = start + inserted.Length;
        bool marked = marking && start < limit;
        Seq<ImeClause> clauses = !marked ? [] : inserted.Clauses.Choose(clause => {
            (int low, int high) = ClampRange(inserted.Text, clause.Start, clause.End);
            return low < high ? Some(new ImeClause(start + low, start + high, clause.Role)) : None;
        }).Strict();
        return inserted with {
            Text = string.Concat(Text.AsSpan(..start), inserted.Text, Text.AsSpan(end..)),
            Anchor = start + Clamp(inserted.Text, inserted.Anchor),
            Focus = start + Clamp(inserted.Text, inserted.Focus),
            Marked = marked ? Some((start, limit)) : None,
            Clauses = marked && clauses.IsEmpty ? [new ImeClause(start, limit, ImeClauseRole.Input)] : clauses,
        };
    }
}

public enum CaretDirection {
    Backward,
    Forward,
    Left,
    Right,
    Up,
    Down,
}

public enum TextGranularity {
    Character,
    Word,
    Line,
    Paragraph,
    Page,
    Document,
}

[Description("Text under edit with its selection, composition and history. Each operation returns the next state, and the same one where it refuses")]
public sealed record TextEditorState(TextSelection Selection, string SavedText) {
    private enum Change {
        None,
        Typing,
        Backspace,
        ForwardDelete,
    }

    private const int MaxUndoDepth = 128;

    public bool Multiline { get; init; }
    public Option<int> MaxLength { get; init; }
    public int Revision { get; init; }
    private Option<TextSelection> BeforeComposition { get; init; }
    private Seq<TextSelection> Earlier { get; init; }
    private Seq<TextSelection> Later { get; init; }
    private Option<float> PreferredX { get; init; }
    private Change LastChange { get; init; }

    public TextEditorState(TextSelection selection) : this(selection, selection.Text) { }

    public bool CanUndo => !Earlier.IsEmpty || IsComposing;
    public bool CanRedo => !IsComposing && !Later.IsEmpty;
    public bool IsComposing => BeforeComposition.IsSome || Selection.HasMarkedText;
    public bool IsModified => !string.Equals(Selection.Text, SavedText, StringComparison.Ordinal) || IsComposing;
    private TextSelection BeforeEdit => BeforeComposition.IfNone(Selection.Unmarked);

    // --- [LIMITS]

    public string Normalized(string text) {
        (string source, string separator) = Lined(text);
        return source.ReplaceLineEndings(separator);
    }

    public bool Fits(string text) => !MaxLength.Exists(most => text.Length > most);

    private (string Source, string Separator) Lined(string text) => Multiline ? (text, "\n") : (text.TrimEnd('\r', '\n'), " ");

    // --- [EDITING]

    public TextEditorState Compose(TextSelection marked, Option<(int Start, int End)> replaced = default) {
        (string source, string separator) = Lined(marked.Text);
        return Advanced(Selection.Replaced(marked with {
            Text = source.ReplaceLineEndings(separator),
            Anchor = At(marked.Anchor),
            Focus = At(marked.Focus),
            Marked = None,
            Clauses = marked.Clauses.Map(clause => clause with { Start = At(clause.Start), End = At(clause.End) }).Strict(),
        }, replaced, marking: true), composing: true);

        int At(int offset) => source[..int.Clamp(offset, 0, source.Length)].ReplaceLineEndings(separator).Length;
    }

    [Description("Inserts text over the range, the composition or the selection. With unmark it only ends a composition that already reads so")]
    public TextEditorState Commit(string text, Option<(int Start, int End)> replaced = default, bool unmark = false) {
        string normalized = Normalized(text);
        TextSelection next = Selection.Replaced(new TextSelection(normalized), replaced, marking: false);
        bool reads = text.Length is 0 || (replaced.IsNone && Selection.Marked.Exists(held => Selection.Text.AsSpan(held.Start..held.End).SequenceEqual(normalized)));
        bool typed = !IsComposing && replaced.IsNone && !Selection.HasSelection && normalized is [var glyph] && !char.IsWhiteSpace(glyph);
        return unmark && reads ? FinishComposition()
            : Fits(next.Text) ? Saved(next, typed ? Change.Typing : Change.None)
            : this;
    }

    [Description("Keeps the composition as one step of the history, or puts back the text before it where it is dropped or does not fit")]
    public TextEditorState FinishComposition(bool commit = true)
        => (IsComposing, commit && Fits(Selection.Text)) switch {
            (false, _) => this,
            (true, false) => Advanced(BeforeEdit),
            (true, true) when string.Equals(BeforeEdit.Text, Selection.Text, StringComparison.Ordinal) => Advanced(Selection.Unmarked()),
            (true, true) => Saved(Selection.Unmarked(), Change.None),
        };

    [Description("Deletes the selection, or from the caret to where a move of the same direction and granularity would put it")]
    public TextEditorState Delete(CaretDirection direction, TextGranularity by = TextGranularity.Character, Option<TextLayout> layout = default, float pageHeight = 0f) {
        (int start, int end) = Selection.Range;
        (int target, Change change) = (start < end, direction, by) switch {
            (true, _, _) => (end, Change.None),
            (_, CaretDirection.Backward, TextGranularity.Character) => (ErasedFrom(Selection.Text, start, layout), Change.Backspace),
            (_, CaretDirection.Forward, TextGranularity.Character) => (Reached(start, direction, by, layout, pageHeight).Offset, Change.ForwardDelete),
            _ => (Reached(start, direction, by, layout, pageHeight).Offset, Change.None),
        };
        return target == start ? this : Saved(Selection.Replaced(new TextSelection(""), Some((start, target)), marking: false), change);
    }

    // --- [NAVIGATION]

    [Description("Moves the caret, or the end of the selection with extend. Left and Right go by what is drawn where the layout is given, and Up and Down need it to reach a line")]
    public TextEditorState Move(CaretDirection direction, TextGranularity by = TextGranularity.Character, bool extend = false,
        Option<TextLayout> layout = default, float pageHeight = 0f) {
        (int start, int end) = Selection.Range;
        (int offset, CaretAffinity affinity, Option<float> x) = (extend || start == end, direction, by) switch {
            (false, not (CaretDirection.Up or CaretDirection.Down), TextGranularity.Character)
                => ToEnd() ? (end, CaretAffinity.Trailing, None) : (start, CaretAffinity.Leading, None),
            _ => Reached(TextSelection.Clamp(Selection.Text, Selection.Focus), direction, by, layout, pageHeight),
        };
        return Navigated(Selection.WithRange(extend ? Selection.Anchor : offset, offset, affinity), x);

        bool ToEnd() => direction is CaretDirection.Forward || (direction is not CaretDirection.Backward
            && (direction is CaretDirection.Right) == TextLayout.Matching(Selection.Text, layout).ForAll(set => set.Rises(start, end)));
    }

    public TextEditorState SelectAll() => Select(0, int.MaxValue, CaretAffinity.Trailing);

    public TextEditorState Select(int anchor, int focus, CaretAffinity affinity = CaretAffinity.Leading) {
        TextEditorState finished = FinishComposition();
        return finished.Navigated(finished.Selection.WithRange(anchor, focus, affinity));
    }

    public TextEditorState Select(TextSelection selection) => FinishComposition().Navigated(selection);

    [Description("Takes in a value changed elsewhere. Another text starts a new history")]
    public TextEditorState Synced(TextSelection external)
        => string.Equals(external.Text, Selection.Text, StringComparison.Ordinal)
            ? external == Selection ? this : this with { Selection = external, Revision = Revision + 1 }
            : new(external) { Multiline = Multiline, MaxLength = MaxLength, Revision = Revision + 1 };

    // --- [HISTORY]

    [Description("Drops a composition, else steps back to before the last edit")]
    public TextEditorState Undo()
        => IsComposing ? FinishComposition(commit: false)
            : Earlier.Last.Map(prior => Advanced(prior) with { Earlier = Earlier.Init, Later = Pushed(Later, Selection) }).IfNone(this);

    public TextEditorState Redo()
        => IsComposing ? this
            : Later.Last.Map(next => Advanced(next) with { Earlier = Pushed(Earlier, Selection), Later = Later.Init }).IfNone(this);

    // --- [TRANSITIONS]

    private TextEditorState Navigated(TextSelection selection, Option<float> preferredX = default)
        => this with {
            Selection = selection,
            PreferredX = preferredX,
            Revision = selection == Selection ? Revision : Revision + 1,
            LastChange = Change.None,
        };

    private TextEditorState Advanced(TextSelection next, bool composing = false)
        => this with {
            Selection = next,
            BeforeComposition = composing ? Some(BeforeEdit) : None,
            Revision = Revision + 1,
            PreferredX = None,
            LastChange = Change.None,
        };

    private TextEditorState Saved(TextSelection next, Change change)
        => Advanced(next) with {
            Earlier = change is not Change.None && change == LastChange && !Earlier.IsEmpty ? Earlier : Pushed(Earlier, BeforeEdit),
            Later = [],
            LastChange = change,
        };

    private static Seq<TextSelection> Pushed(Seq<TextSelection> history, TextSelection snapshot)
        => history.Last == Some(snapshot)
            ? history
            : (history.Count >= MaxUndoDepth ? history.Tail : history).Add(snapshot);

    // --- [BOUNDARIES]

    private (int Offset, CaretAffinity Affinity, Option<float> X) Reached(int offset, CaretDirection direction, TextGranularity by, Option<TextLayout> layout, float pageHeight) {
        Option<TextLayout> laid = TextLayout.Matching(Selection.Text, layout);
        bool sideways = direction is CaretDirection.Left or CaretDirection.Right;
        bool ahead = direction is CaretDirection.Forward or CaretDirection.Down
            || (sideways && (direction is CaretDirection.Right) != laid.Exists(set => set.DirectionAt(offset) is TextDirection.RightToLeft));
        return (by, direction) switch {
            (TextGranularity.Character, CaretDirection.Up or CaretDirection.Down) => Vertical(0f),
            (TextGranularity.Page, _) => Vertical(pageHeight),
            (TextGranularity.Character or TextGranularity.Word, _) => laid.Filter(_ => sideways)
                .Map(set => set.Stepped(offset, Selection.Affinity, direction is CaretDirection.Right, by is TextGranularity.Word))
                .Map(static stop => (stop.Offset, stop.Affinity, Option<float>.None))
                .IfNone(() => (by is TextGranularity.Word ? WordStep(Selection.Text, offset, ahead, laid) : GraphemeStep(Selection.Text, offset, ahead, laid), CaretAffinity.Leading, None)),
            (TextGranularity.Line, _) => Edge(laid.Map(set => set.LineRange(offset, Selection.Affinity)).IfNone(() => TextBoundaries.ParagraphAt(Selection.Text, offset))),
            (TextGranularity.Paragraph, _) => Edge(TextBoundaries.ParagraphAt(Selection.Text, ahead ? offset + 1 : offset - 1)),
            (TextGranularity.Document, _) => Edge((0, Selection.Length)),
        };

        (int, CaretAffinity, Option<float>) Edge((int Start, int End) range) => ahead ? (range.End, CaretAffinity.Trailing, None) : (range.Start, CaretAffinity.Leading, None);

        (int, CaretAffinity, Option<float>) Vertical(float distance) {
            Option<TextCaret> caret = laid.Map(set => set.Caret(offset, Selection.Affinity));
            Option<float> x = PreferredX || caret.Map(static held => held.Primary.Left);
            return (from set in laid
                    from current in caret
                    let adjacent = current.Line + (ahead ? 1 : -1)
                    where adjacent >= 0 && adjacent < set.Lines.Count
                    from column in x
                    let origin = set.Lines[current.Line].Top
                    let neighbor = set.Lines[adjacent].Top
                    let y = ahead ? float.Max(neighbor, origin + distance) : float.Min(neighbor, origin - distance)
                    where y >= 0f && y < set.Size.Height
                    let reached = set.Caret(new SKPoint(column, y))
                    select (reached.Offset, reached.Affinity, x))
                .IfNone(() => ahead ? (Selection.Length, CaretAffinity.Trailing, x) : (0, CaretAffinity.Leading, x));
        }
    }

    private static int GraphemeStep(string text, int offset, bool forward, Option<TextLayout> layout) {
        Seq<int> boundaries = TextLayout.Graphemes(text, layout);
        return forward ? TextBoundaries.Around(boundaries, offset).End : TextBoundaries.Nearest(boundaries, offset - 1);
    }

    private static int ErasedFrom(string text, int offset, Option<TextLayout> layout) {
        const int ZeroWidthNonJoiner = 0x200C;
        int first = GraphemeStep(text, offset, forward: false, layout);
        return Rune.DecodeFromUtf16(text.AsSpan(first..offset), out Rune letter, out _) is OperationStatus.Done
            && Rune.DecodeLastFromUtf16(text.AsSpan(first..offset), out Rune last, out int length) is OperationStatus.Done
            && (last.Value is ZeroWidthNonJoiner || (Rune.GetUnicodeCategory(letter) is UnicodeCategory.OtherLetter
                && !UnicodeProperties.HasBinaryProperty(last.Value, UnicodeBinaryProperty.VariationSelector)
                && UnicodeProperties.GetGraphemeClusterBreak(last.Value) is not (UnicodeGraphemeClusterBreak.L or UnicodeGraphemeClusterBreak.V or UnicodeGraphemeClusterBreak.T)))
            ? offset - length : first;
    }

    private static int WordStep(string text, int offset, bool forward, Option<TextLayout> layout) {
        Seq<int> breaks = WordBreaks(text, layout);
        return forward
            ? breaks.Find(stop => stop > offset && !text.AsSpan(offset..stop).IsWhiteSpace()).IfNone(text.Length)
            : breaks.TakeWhile(stop => stop < offset).Rev().Find(stop => !text.AsSpan(stop..offset).IsWhiteSpace()).IfNone(0);
    }

    private static Seq<int> WordBreaks(string text, Option<TextLayout> layout)
        => TextLayout.Matching(text, layout).Map(static set => set.Paragraph.WordBoundaries).IfNone(() => TextBoundaries.Words(text, CultureInfo.InvariantCulture));
}
