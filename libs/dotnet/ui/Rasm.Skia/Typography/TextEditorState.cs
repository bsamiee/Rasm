using System.Buffers;
using System.Globalization;
using System.Text;
using ICU4N.Text;
using Meziantou.Framework;
using Rasm.Skia.Editing.Properties;
using SkiaSharp;
using Topten.RichTextKit;

namespace Rasm.Skia.Typography;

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

public sealed record TextEditorState(TextSelection Selection, string BaselineText) {
    private enum Change {
        None,
        Typing,
        Backspace,
        ForwardDelete,
    }

    private const int MaxUndoDepth = 128;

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

    public static string Normalize(string text, TextRules rules) {
        (string source, string separator) = LineInput(text, rules);
        return source.ReplaceLineEndings(separator);
    }

    private static (string Source, string Separator) LineInput(string text, TextRules rules)
        => rules.Lines <= 1 ? (text.TrimEnd('\r', '\n'), " ") : (text, "\n");

    public static bool FitsLength(string text, TextRules rules) => !rules.Length.Exists(most => text.Length > most);

    public TextEditorState Synced(TextSelection external)
        => string.Equals(external.Text, Selection.Text, StringComparison.Ordinal)
            ? external == Selection ? this : this with { Selection = external, Revision = Revision + 1 }
            : From(external, revision: Revision + 1);

    public (TextEditorState State, bool Changed) Compose(TextSelection marked, Option<(int Start, int End)> replaced,
        Seq<ImeClause> clauses, Option<CaretAffinity> affinity, Option<int> expectedRevision, TextRules rules)
        => expectedRevision.Exists(revision => revision != Revision)
            ? (this, false)
            : (Advanced(Selection.Replaced(NormalizedSelection(marked, clauses, affinity, rules), replaced, marking: true), composing: true), true);

    private static TextSelection NormalizedSelection(TextSelection selection, Seq<ImeClause> clauses, Option<CaretAffinity> affinity, TextRules rules) {
        (string source, string separator) = LineInput(selection.Text, rules);
        return new(source.ReplaceLineEndings(separator), Offset(selection.Anchor), Offset(selection.Focus)) {
            Affinity = affinity.IfNone(selection.Affinity),
            Clauses = (clauses.IsEmpty ? selection.Clauses : clauses).Map(clause => clause with {
                Start = Offset(clause.Start),
                End = Offset(clause.End),
            }),
        };

        int Offset(int at) => source[..int.Clamp(at, 0, source.Length)].ReplaceLineEndings(separator).Length;
    }

    public (TextEditorState State, bool Accepted) Commit(string text, Option<(int Start, int End)> replaced,
        Option<int> expectedRevision, TextRules rules, bool unmark = false) {
        string normalized = Normalize(text, rules);
        return (expectedRevision.Exists(revision => revision != Revision), unmark) switch {
            (true, _) => (this, false),
            (false, true) when text.Length is 0 || (replaced.IsNone && Selection.Marked.Exists(held =>
                Selection.Text.AsSpan(held.Start..held.End).SequenceEqual(normalized))) => (Settle(commit: true, rules), true),
            (false, _) => Accepted(Selection.Replaced(new TextSelection(normalized), replaced, marking: false),
                rules, !IsComposing && replaced.IsNone && !Selection.HasSelection && normalized is [var glyph] && !char.IsWhiteSpace(glyph)
                    ? Change.Typing : Change.None),
        };
    }

    public (TextEditorState State, bool Accepted) ApplySuggestion(string suggestion, TextRules rules)
        => Accepted(new TextSelection(Normalize(suggestion, rules)) { Affinity = CaretAffinity.Trailing }, rules, Change.None);

    public TextEditorState CancelComposition()
        => IsComposing ? Advanced(BeforeComposition.IfNone(Selection.Unmarked)) : this;

    public TextEditorState Settle(bool commit, TextRules rules)
        => (IsComposing, commit && FitsLength(Selection.Text, rules)) switch {
            (false, _) => this,
            (true, true) when BeforeComposition.Exists(held => !string.Equals(held.Text, Selection.Text, StringComparison.Ordinal))
                => Saved(Selection.Unmarked(), Change.None),
            (true, true) => Advanced(Selection.Unmarked()),
            (true, _) => CancelComposition(),
        };

    internal TextEditorState Delete(bool forward, bool byWord, bool toLineEnd, Option<Typeset> typeset) {
        (int start, int end) = Selection.Range;
        int target = (start == end, toLineEnd, byWord) switch {
            (false, _, _) => end,
            (true, true, _) => LineEdge(start, forward, typeset),
            (true, false, true) => WordStep(Selection.Text, start, forward, typeset),
            (true, false, false) => forward ? GraphemeStep(Selection.Text, start, forward: true, typeset) : ErasedFrom(Selection.Text, start, typeset),
        };
        Change kind = (start == end && !byWord && !toLineEnd, forward) switch {
            (true, true) => Change.ForwardDelete,
            (true, false) => Change.Backspace,
            (false, _) => Change.None,
        };
        return target == start ? this : Saved(Selection.Replaced(new TextSelection(""), Some((start, target)), marking: false), kind);
    }

    // --- [NAVIGATION]

    internal TextEditorState Move(TextMove move, bool extend, Option<Typeset> typeset, float pageHeight) {
        (int start, int end) = Selection.Range;
        int focus = TextSelection.ClampUtf16(Selection.Text, Selection.Focus);
        Option<Typeset> matched = TextSource.Matching(Selection.Text, typeset);
        Option<CaretGeometry> caret = matched.Map(set => set.CaretAt(focus, Selection.Affinity));
        bool forward = (move is TextMove.Right or TextMove.WordRight) != caret.Exists(static held => held.IsRtl);
        bool ending = move is TextMove.LineEnd || (move is TextMove.LineLeft or TextMove.LineRight
            && (move is TextMove.LineRight) != matched.Exists(set => set.DirectionAt(focus) is TextDirection.RTL));
        ((int Offset, CaretAffinity Affinity) Stop, Option<float> PreferredX) step = move switch {
            TextMove.Left or TextMove.Right when !extend && start < end => ((forward ? end : start, CaretAffinity.Leading), None),
            TextMove.Left or TextMove.Right => (matched.Map(set => set.StepVisual(focus, Selection.Affinity, move is TextMove.Right))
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

    public TextEditorState SelectAll(TextRules rules) => SelectRange(0, int.MaxValue, CaretAffinity.Trailing, rules);

    public TextEditorState SelectRange(int anchor, int focus, CaretAffinity affinity, TextRules rules) {
        TextEditorState settled = Settle(commit: true, rules);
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

    internal TextEditorState Navigated(TextSelection selection, Option<float> preferredX = default)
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

    private (TextEditorState State, bool Accepted) Accepted(TextSelection next, TextRules rules, Change kind)
        => FitsLength(next.Text, rules) ? (Saved(next, kind), true) : (this, false);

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
        string text, bool up, float distance, Option<float> preferredX, Option<Typeset> typeset, Option<CaretGeometry> caret) {
        Option<float> x = preferredX || caret.Map(static held => held.Primary.Left);
        return (from set in typeset
                from current in caret
                let adjacent = current.Line + (up ? -1 : 1)
                where adjacent >= 0 && adjacent < set.Lines.Count
                from column in x
                let origin = set.Lines[current.Line].Y
                let neighbor = set.Lines[adjacent].Y
                let y = up ? float.Min(neighbor, origin - distance) : float.Max(neighbor, origin + distance)
                where y >= 0f && y < set.Size.Height
                let hit = set.HitTest(new SKPoint(column, y))
                select ((hit.Offset, hit.Affinity), x))
            .IfNone(up ? ((0, CaretAffinity.Leading), x) : ((text.Length, CaretAffinity.Trailing), x));
    }

    private static int GraphemeStep(string text, int offset, bool forward, Option<Typeset> typeset) {
        ReadOnlySpan<int> edges = TextSource.Graphemes(text, typeset).AsSpan();
        return edges[int.Clamp(forward ? Paragraph.Past(edges, offset) : Paragraph.Past(edges, offset - 1) - 1, 0, edges.Length - 1)];
    }

    private static int ErasedFrom(string text, int offset, Option<Typeset> typeset) {
        const int ZeroWidthNonJoiner = 0x200C;
        int first = GraphemeStep(text, offset, forward: false, typeset);
        return Rune.DecodeFromUtf16(text.AsSpan(first..offset), out Rune letter, out _) is OperationStatus.Done
            && Rune.DecodeLastFromUtf16(text.AsSpan(first..offset), out Rune last, out int length) is OperationStatus.Done
            && (last.Value is ZeroWidthNonJoiner || (Rune.GetUnicodeCategory(letter) is UnicodeCategory.OtherLetter
                && !UnicodeProperties.HasBinaryProperty(last.Value, UnicodeBinaryProperty.VariationSelector)
                && UnicodeProperties.GetGraphemeClusterBreak(last.Value) is not (UnicodeGraphemeClusterBreak.L or UnicodeGraphemeClusterBreak.V or UnicodeGraphemeClusterBreak.T)))
            ? offset - length : first;
    }

    private static int WordStep(string text, int offset, bool forward, Option<Typeset> typeset) {
        Seq<int> breaks = WordBreaks(text, typeset);
        return forward
            ? breaks.Find(stop => stop > offset && !text.AsSpan(offset..stop).IsWhiteSpace()).IfNone(text.Length)
            : breaks.TakeWhile(stop => stop < offset).Rev().Find(stop => !text.AsSpan(stop..offset).IsWhiteSpace()).IfNone(0);
    }

    internal static (int Start, int End) WordBounds(string text, int offset, Option<Typeset> typeset) {
        ReadOnlySpan<int> breaks = WordBreaks(text, typeset).AsSpan();
        int next = Paragraph.Past(breaks, TextSelection.ClampUtf16(text, offset));
        return (next > 0 ? breaks[next - 1] : 0, next < breaks.Length ? breaks[next] : text.Length);
    }

    private int LineEdge(int offset, bool forward, Option<Typeset> typeset) {
        (int start, int end) = LineBounds(Selection.Text, offset, Selection.Affinity, typeset);
        return forward ? end : start;
    }

    internal static (int Start, int End) LineBounds(string text, int offset, CaretAffinity affinity, Option<Typeset> typeset)
        => TextSource.Matching(text, typeset).Filter(static set => !set.Lines.IsEmpty).Match(
            Some: set => set.LineRange(offset, affinity),
            None: () => {
                int clamped = TextSelection.ClampUtf16(text, offset);
                return (text.AsSpan(0, clamped).LastIndexOf('\n') + 1, text.IndexOf('\n', clamped) switch { < 0 => text.Length, var newline => newline });
            });

    private static Seq<int> WordBreaks(string text, Option<Typeset> typeset)
        => TextSource.Matching(text, typeset).Map(static set => set.Source.WordBoundaries)
            .IfNone(() => Shaping.Breaks(BreakIterator.GetWordInstance(CultureInfo.InvariantCulture), text));
}
