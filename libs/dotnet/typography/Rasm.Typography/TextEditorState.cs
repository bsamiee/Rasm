using System.Buffers;
using System.Globalization;
using System.Text;
using Meziantou.Framework;
using SkiaSharp;

namespace Rasm.Typography;

// --- [TYPES] ---------------------------------------------------------------------------

public enum TextMove {
    Left,
    Right,
    WordLeft,
    WordRight,
    LineLeft,
    LineRight,
    LineStart,
    LineEnd,
    Up,
    Down,
    PageUp,
    PageDown,
    DocumentStart,
    DocumentEnd,
}

public sealed record TextLimits {
    public int Lines { get; init; } = 1;
    public Option<int> Length { get; init; }

    public string Normalized(string text) {
        (string source, string separator) = Input(text);
        return source.ReplaceLineEndings(separator);
    }

    public bool Fits(string text) => !Length.Exists(most => text.Length > most);

    internal TextSelection Normalized(TextSelection selection) {
        (string source, string separator) = Input(selection.Text);
        return selection with {
            Text = source.ReplaceLineEndings(separator),
            Anchor = At(selection.Anchor),
            Focus = At(selection.Focus),
            Marked = None,
            Clauses = selection.Clauses.Map(clause => clause with { Start = At(clause.Start), End = At(clause.End) }).Strict(),
        };

        int At(int offset) => source[..int.Clamp(offset, 0, source.Length)].ReplaceLineEndings(separator).Length;
    }

    private (string Source, string Separator) Input(string text) => Lines <= 1 ? (text.TrimEnd('\r', '\n'), " ") : (text, "\n");
}

public sealed record TextEditorState(TextSelection Selection, string BaselineText) {
    private enum Change {
        None,
        Typing,
        Backspace,
        ForwardDelete,
    }

    private const int MaxUndoDepth = 128;

    public TextLimits Limits { get; init; } = new();
    private Option<TextSelection> BeforeComposition { get; init; }
    public Seq<TextSelection> UndoHistory { get; init; }
    public Seq<TextSelection> RedoHistory { get; init; }
    public int Revision { get; init; }
    public Option<float> PreferredX { get; init; }
    public Option<string> PendingConfirmation { get; init; }
    private Change LastKind { get; init; }

    public TextEditorState(TextSelection selection) : this(selection, selection.Text) { }

    public bool CanUndo => !UndoHistory.IsEmpty || IsComposing;

    public bool CanRedo => !IsComposing && !RedoHistory.IsEmpty;

    public bool IsComposing => BeforeComposition.IsSome || Selection.HasMarkedText;

    public bool Dirty => !string.Equals(Selection.Text, BaselineText, StringComparison.Ordinal) || IsComposing;

    private TextSelection BeforeEdit => BeforeComposition.IfNone(Selection.Unmarked);

    public static TextEditorState From(TextSelection selection, string? baseline = null, int revision = 0)
        => new(selection, baseline ?? selection.Text) {
            Revision = revision,
            BeforeComposition = selection.Marked.Filter(static range => range.Start < range.End).Map(_ => selection.Unmarked()),
        };

    // --- [EDITING]

    public TextEditorState Synced(TextSelection external)
        => string.Equals(external.Text, Selection.Text, StringComparison.Ordinal)
            ? external == Selection ? this : this with { Selection = external, Revision = Revision + 1 }
            : From(external, revision: Revision + 1) with { Limits = Limits };

    public (TextEditorState State, bool Changed) Compose(TextSelection marked, Option<(int Start, int End)> replaced,
        Seq<ImeClause> clauses, Option<CaretAffinity> affinity, Option<int> expectedRevision)
        => expectedRevision.Exists(revision => revision != Revision)
            ? (this, false)
            : (Advanced(Selection.Replaced(Limits.Normalized(marked with {
                Affinity = affinity.IfNone(marked.Affinity),
                Clauses = clauses.IsEmpty ? marked.Clauses : clauses,
            }), replaced, marking: true), composing: true), true);

    public (TextEditorState State, bool Accepted) Commit(string text, Option<(int Start, int End)> replaced,
        Option<int> expectedRevision, bool unmark = false) {
        string normalized = Limits.Normalized(text);
        return (expectedRevision.Exists(revision => revision != Revision), unmark) switch {
            (true, _) => (this, false),
            (false, true) when text.Length is 0 || (replaced.IsNone && Selection.Marked.Exists(held =>
                Selection.Text.AsSpan(held.Start..held.End).SequenceEqual(normalized))) => (Settle(commit: true), true),
            (false, _) => Accepted(Selection.Replaced(new TextSelection(normalized), replaced, marking: false),
                !IsComposing && replaced.IsNone && !Selection.HasSelection && normalized is [var glyph] && !char.IsWhiteSpace(glyph)
                    ? Change.Typing : Change.None),
        };
    }

    public (TextEditorState State, bool Accepted) ApplySuggestion(string suggestion)
        => Accepted(new TextSelection(Limits.Normalized(suggestion)) { Affinity = CaretAffinity.Trailing }, Change.None);

    public TextEditorState CancelComposition()
        => IsComposing ? Advanced(BeforeComposition.IfNone(Selection.Unmarked)) : this;

    public TextEditorState Settle(bool commit)
        => (IsComposing, commit && Limits.Fits(Selection.Text)) switch {
            (false, _) => this,
            (true, true) when BeforeComposition.Exists(held => !string.Equals(held.Text, Selection.Text, StringComparison.Ordinal))
                => Saved(Selection.Unmarked(), Change.None),
            (true, true) => Advanced(Selection.Unmarked()),
            (true, _) => CancelComposition(),
        };

    public TextEditorState Delete(bool forward, bool byWord = false, bool toLineEnd = false, Option<TextLayout> layout = default) {
        (int start, int end) = Selection.Range;
        int target = (start == end, toLineEnd, byWord) switch {
            (false, _, _) => end,
            (true, true, _) => LineEdge(start, forward, layout),
            (true, false, true) => WordStep(Selection.Text, start, forward, layout),
            (true, false, false) => forward ? GraphemeStep(Selection.Text, start, forward: true, layout) : ErasedFrom(Selection.Text, start, layout),
        };
        Change kind = (start == end && !byWord && !toLineEnd, forward) switch {
            (true, true) => Change.ForwardDelete,
            (true, false) => Change.Backspace,
            (false, _) => Change.None,
        };
        return target == start ? this : Saved(Selection.Replaced(new TextSelection(""), Some((start, target)), marking: false), kind);
    }

    // --- [NAVIGATION]

    public TextEditorState Move(TextMove move, bool extend, Option<TextLayout> layout = default, float pageHeight = 0f) {
        (int start, int end) = Selection.Range;
        int focus = TextSelection.Clamp(Selection.Text, Selection.Focus);
        Option<TextLayout> matched = TextSource.Matching(Selection.Text, layout);
        Option<TextCaret> caret = matched.Map(set => set.Caret(focus, Selection.Affinity));
        bool forward = (move is TextMove.Right or TextMove.WordRight) != caret.Exists(static held => held.IsRtl);
        bool ending = move is TextMove.LineEnd || (move is TextMove.LineLeft or TextMove.LineRight
            && (move is TextMove.LineRight) != matched.Exists(set => set.DirectionAt(focus) is TextDirection.RightToLeft));
        ((int Offset, CaretAffinity Affinity) Stop, Option<float> PreferredX) step = move switch {
            TextMove.Left or TextMove.Right when !extend && start < end => ((forward ? end : start, CaretAffinity.Leading), None),
            TextMove.Left or TextMove.Right => (matched.Map(set => set.Stepped(focus, Selection.Affinity, move is TextMove.Right))
                .IfNone(() => (GraphemeStep(Selection.Text, focus, move is TextMove.Right, None), CaretAffinity.Leading)), None),
            TextMove.WordLeft or TextMove.WordRight => ((WordStep(Selection.Text, focus, forward, matched), CaretAffinity.Leading), None),
            TextMove.LineLeft or TextMove.LineRight or TextMove.LineStart or TextMove.LineEnd
                => ((LineEdge(focus, ending, matched), ending ? CaretAffinity.Trailing : CaretAffinity.Leading), None),
            TextMove.Up or TextMove.Down or TextMove.PageUp or TextMove.PageDown => VerticalStep(Selection.Text, move is TextMove.Up or TextMove.PageUp,
                move is TextMove.PageUp or TextMove.PageDown ? pageHeight : 0f, PreferredX, matched, caret),
            TextMove.DocumentStart => ((0, CaretAffinity.Leading), None),
            TextMove.DocumentEnd => ((Selection.Length, CaretAffinity.Trailing), None),
        };
        return Navigated(Selection.WithRange(extend ? Selection.Anchor : step.Stop.Offset, step.Stop.Offset, step.Stop.Affinity), step.PreferredX);
    }

    public TextEditorState SelectAll() => SelectRange(0, int.MaxValue, CaretAffinity.Trailing);

    public TextEditorState SelectRange(int anchor, int focus, CaretAffinity affinity = CaretAffinity.Leading) {
        TextEditorState settled = Settle(commit: true);
        return settled.Navigated(settled.Selection.WithRange(anchor, focus, affinity));
    }

    // --- [HISTORY]

    public (TextEditorState State, bool Changed) Undo() => Recalled(undo: true);

    public (TextEditorState State, bool Changed) Redo() => Recalled(undo: false);

    private (TextEditorState State, bool Changed) Recalled(bool undo)
        => (IsComposing, undo) switch {
            (true, true) => (CancelComposition(), true),
            (true, false) => (this, false),
            (false, _) => (undo ? UndoHistory : RedoHistory).Last.Map(next =>
                (Advanced(next) with {
                    UndoHistory = undo ? UndoHistory.Init : Pushed(UndoHistory, Selection.Unmarked()),
                    RedoHistory = undo ? Pushed(RedoHistory, Selection.Unmarked()) : RedoHistory.Init,
                }, true)).IfNone((this, false)),
        };

    // --- [TRANSITIONS]

    public TextEditorState Navigated(TextSelection selection, Option<float> preferredX = default)
        => this with {
            Selection = selection,
            PreferredX = preferredX,
            Revision = selection == Selection ? Revision : Revision + 1,
            LastKind = Change.None,
        };

    private TextEditorState Advanced(TextSelection next, bool composing = false)
        => this with {
            Selection = next,
            BeforeComposition = composing ? Some(BeforeEdit) : None,
            Revision = Revision + 1,
            PreferredX = None,
            PendingConfirmation = None,
            LastKind = Change.None,
        };

    private (TextEditorState State, bool Accepted) Accepted(TextSelection next, Change kind)
        => Limits.Fits(next.Text) ? (Saved(next, kind), true) : (this, false);

    private TextEditorState Saved(TextSelection next, Change kind)
        => Advanced(next) with {
            UndoHistory = kind is not Change.None && kind == LastKind && !UndoHistory.IsEmpty ? UndoHistory : Pushed(UndoHistory, BeforeEdit),
            RedoHistory = [],
            LastKind = kind,
        };

    private static Seq<TextSelection> Pushed(Seq<TextSelection> history, TextSelection snapshot)
        => history.Last == Some(snapshot)
            ? history
            : (history.Count >= MaxUndoDepth ? history.Tail : history).Add(snapshot);

    // --- [BOUNDARIES]

    private static ((int Offset, CaretAffinity Affinity) Stop, Option<float> PreferredX) VerticalStep(
        string text, bool up, float distance, Option<float> preferredX, Option<TextLayout> layout, Option<TextCaret> caret) {
        Option<float> x = preferredX || caret.Map(static held => held.Primary.Left);
        return (from set in layout
                from current in caret
                let adjacent = current.Line + (up ? -1 : 1)
                where adjacent >= 0 && adjacent < set.Lines.Count
                from column in x
                let origin = set.Lines[current.Line].Top
                let neighbor = set.Lines[adjacent].Top
                let y = up ? float.Min(neighbor, origin - distance) : float.Max(neighbor, origin + distance)
                where y >= 0f && y < set.Size.Height
                let hit = set.Hit(new SKPoint(column, y))
                select ((hit.Offset, hit.Affinity), x))
            .IfNone(up ? ((0, CaretAffinity.Leading), x) : ((text.Length, CaretAffinity.Trailing), x));
    }

    private static int GraphemeStep(string text, int offset, bool forward, Option<TextLayout> layout) {
        Seq<int> boundaries = TextSource.Graphemes(text, layout);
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

    private int LineEdge(int offset, bool forward, Option<TextLayout> layout) {
        (int start, int end) = TextSource.Matching(Selection.Text, layout).Map(set => set.LineRange(offset, Selection.Affinity))
            .IfNone(() => TextBoundaries.LineAt(Selection.Text, offset));
        return forward ? end : start;
    }

    private static Seq<int> WordBreaks(string text, Option<TextLayout> layout)
        => TextSource.Matching(text, layout).Map(static set => set.Source.WordBoundaries).IfNone(() => TextBoundaries.Words(text, CultureInfo.InvariantCulture));
}
