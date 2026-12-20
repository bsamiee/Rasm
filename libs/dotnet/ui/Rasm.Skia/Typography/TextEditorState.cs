using System.Globalization;
using ICU4N.Text;
using Rasm.Skia.Editing.Properties;
using SkiaSharp;

namespace Rasm.Skia.Typography;

public enum TextMove {
    Left,
    Right,
    WordLeft,
    WordRight,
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
    private const int MaxUndoDepth = 128;

    public TextEditorState(TextSelection selection) : this(selection, selection.Text) { }

    private Option<TextSelection> BeforeComposition { get; init; }
    public Seq<TextSelection> UndoHistory { get; init; }
    public Seq<TextSelection> RedoHistory { get; init; }
    public int Revision { get; init; }
    public Option<float> PreferredX { get; init; }
    public Option<string> PendingConfirmation { get; init; }
    private Change LastKind { get; init; }

    private enum Change {
        None,
        Typing,
        Backspace,
        ForwardDelete,
    }

    public bool CanUndo => !UndoHistory.IsEmpty || IsComposing;

    public bool CanRedo => !IsComposing && !RedoHistory.IsEmpty;

    public bool IsComposing => BeforeComposition.IsSome || Selection.HasMarkedText;

    public bool Dirty => !string.Equals(Selection.Text, BaselineText, StringComparison.Ordinal) || IsComposing;

    public static TextEditorState From(TextSelection selection, string? baseline = null, int revision = 0)
        => new(selection, baseline ?? selection.Text) {
            Revision = revision,
            BeforeComposition = selection.Marked.Filter(static range => range.Start < range.End).Map(_ => selection.Unmarked()),
        };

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
            : (Advanced(Selection.Replaced(NormalizedSelection(marked, clauses, affinity, rules), replaced, marking: true)), true);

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
        => (IsComposing, commit) switch {
            (false, _) => this,
            (true, true) when FitsLength(Selection.Text, rules) => Advanced(Selection.Unmarked()) with {
                UndoHistory = BeforeComposition.Filter(held => !string.Equals(held.Text, Selection.Text, StringComparison.Ordinal))
                    .Map(held => Pushed(UndoHistory, held)).IfNone(UndoHistory),
                RedoHistory = BeforeComposition.IsSome ? [] : RedoHistory,
            },
            (true, _) => CancelComposition(),
        };

    internal TextEditorState Delete(bool forward, bool byWord, bool toLineEnd, Option<Typeset> typeset) {
        (int start, int end) = Selection.Range;
        int target = (start == end, toLineEnd, byWord) switch {
            (false, _, _) => end,
            (true, true, _) => LineEdge(start, forward, typeset),
            (true, false, true) => WordStep(Selection.Text, start, forward, typeset),
            (true, false, false) => GraphemeStep(Selection.Text, start, forward, typeset),
        };
        Change kind = (start == end && !byWord && !toLineEnd, forward) switch {
            (true, true) => Change.ForwardDelete,
            (true, false) => Change.Backspace,
            (false, _) => Change.None,
        };
        return target == start ? this : Saved(Selection.Replaced(new TextSelection(""), Some((start, target)), marking: false), kind);
    }

    internal TextEditorState Move(TextMove move, bool extend, Option<Typeset> typeset, float pageHeight) {
        (int start, int end) = Selection.Range;
        int focus = TextSelection.ClampUtf16(Selection.Text, Selection.Focus);
        Option<CaretGeometry> caret = typeset.Map(set => set.CaretAt(focus, Selection.Affinity));
        bool forward = (move is TextMove.Right or TextMove.WordRight) != caret.Exists(static held => held.IsRtl);
        (int target, CaretAffinity affinity, Option<float> nextX) = move switch {
            TextMove.Left or TextMove.Right when !extend && start < end => (forward ? end : start, CaretAffinity.Leading, Option<float>.None),
            TextMove.Left or TextMove.Right => HorizontalStep(Selection.Text, focus, forward, typeset),
            TextMove.WordLeft or TextMove.WordRight => (WordStep(Selection.Text, focus, forward, typeset), CaretAffinity.Leading, Option<float>.None),
            TextMove.LineStart => (LineEdge(focus, forward: false, typeset), CaretAffinity.Leading, Option<float>.None),
            TextMove.LineEnd => (LineEdge(focus, forward: true, typeset), CaretAffinity.Trailing, Option<float>.None),
            TextMove.Up or TextMove.Down or TextMove.PageUp or TextMove.PageDown => VerticalStep(Selection.Text, move is TextMove.Up or TextMove.PageUp,
                move is TextMove.PageUp or TextMove.PageDown ? pageHeight : 0f, PreferredX, typeset, caret),
            TextMove.DocumentStart => (0, CaretAffinity.Leading, Option<float>.None),
            TextMove.DocumentEnd => (Selection.Length, CaretAffinity.Trailing, Option<float>.None),
        };
        return Navigated(Selection.WithRange(extend ? Selection.Anchor : target, target, affinity), nextX);
    }

    public TextEditorState SelectAll(TextRules rules) => Select(0, static selection => selection.Length, CaretAffinity.Trailing, rules);

    public TextEditorState SelectRange(int anchor, int focus, CaretAffinity affinity, TextRules rules) => Select(anchor, _ => focus, affinity, rules);

    private TextEditorState Select(int anchor, Func<TextSelection, int> focus, CaretAffinity affinity, TextRules rules) {
        TextEditorState settled = Settle(commit: true, rules);
        return settled.Navigated(settled.Selection.WithRange(anchor, focus(settled.Selection), affinity));
    }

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

    private TextEditorState Advanced(TextSelection next)
        => this with {
            Selection = next,
            BeforeComposition = next.Marked.Map(_ => BeforeEdit),
            Revision = Revision + 1,
            PreferredX = None,
            PendingConfirmation = None,
            LastKind = Change.None,
        };

    private TextSelection BeforeEdit => BeforeComposition.IfNone(Selection.Unmarked);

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

    private static (int Offset, CaretAffinity Affinity, Option<float> PreferredX) HorizontalStep(string text, int focus, bool forward, Option<Typeset> typeset) {
        int next = GraphemeStep(text, focus, forward, typeset);
        bool trailing = forward && typeset.Exists(set => set.Lines.Exists(line => !line.HardBreak && line.End == next && line.Start < line.End));
        return (next, trailing ? CaretAffinity.Trailing : CaretAffinity.Leading, None);
    }

    private static (int Offset, CaretAffinity Affinity, Option<float> PreferredX) VerticalStep(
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
                select (hit.Offset, hit.Affinity, x))
            .IfNone(up ? (0, CaretAffinity.Leading, x) : (text.Length, CaretAffinity.Trailing, x));
    }

    private static int GraphemeStep(string text, int offset, bool forward, Option<Typeset> typeset) {
        Seq<int> breaks = typeset.Filter(set => set.Source.Length == text.Length).Map(static set => set.Source.GraphemeBoundaries).IfNone(() => Shaping.GraphemeBreaks(text));
        return forward
            ? breaks.Find(stop => stop > offset).IfNone(text.Length)
            : breaks.TakeWhile(stop => stop < offset).Last.IfNone(0);
    }

    private static int WordStep(string text, int offset, bool forward, Option<Typeset> typeset) {
        Seq<int> breaks = WordBreaks(text, typeset);
        return forward
            ? breaks.Find(stop => stop > offset && !text.AsSpan(offset..stop).IsWhiteSpace()).IfNone(text.Length)
            : breaks.TakeWhile(stop => stop < offset).Rev().Find(stop => !text.AsSpan(stop..offset).IsWhiteSpace()).IfNone(0);
    }

    internal static (int Start, int End) WordBounds(string text, int offset, Option<Typeset> typeset) {
        Seq<int> breaks = WordBreaks(text, typeset);
        int clamped = TextSelection.ClampUtf16(text, offset);
        int start = breaks.TakeWhile(stop => stop <= clamped).Last.IfNone(0);
        int end = breaks.Find(stop => stop > clamped).IfNone(text.Length);
        return (start, end);
    }

    private int LineEdge(int offset, bool forward, Option<Typeset> typeset) {
        (int start, int end) = LineBounds(Selection.Text, offset, Selection.Affinity, typeset);
        return forward ? end : start;
    }

    internal static (int Start, int End) LineBounds(string text, int offset, CaretAffinity affinity, Option<Typeset> typeset)
        => typeset.Filter(set => !set.Lines.IsEmpty && set.Source.Length == text.Length).Match(
            Some: set => {
                Typeset.Line line = set.Lines[set.CaretAt(offset, affinity).Line];
                return (line.Start, line.ContentEnd(text));
            },
            None: () => {
                int clamped = TextSelection.ClampUtf16(text, offset);
                int start = clamped > 0 ? text.LastIndexOf('\n', clamped - 1) + 1 : 0;
                int newline = text.IndexOf('\n', clamped);
                int end = newline >= 0 ? newline : text.Length;
                return (start, end);
            });

    private static Seq<int> WordBreaks(string text, Option<Typeset> typeset)
        => typeset.Filter(set => set.Source.Length == text.Length).Map(static set => set.Source.WordBoundaries)
            .IfNone(() => Shaping.Breaks(BreakIterator.GetWordInstance(CultureInfo.InvariantCulture), text));
}
