using System.Diagnostics.CodeAnalysis;
using System.Globalization;
using HarfBuzzSharp;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Media;
using Rasm.UI.Parts;
using Rasm.UI.Styling;
using SkiaSharp;
using SuperLinq;
using Topten.RichTextKit;

namespace Rasm.UI.Typography;

// --- [MODELS] --------------------------------------------------------------------------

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

internal enum TextEditKind {
    None,
    Typing,
    Deleting,
    Composing,
    Replacing,
    Navigation,
}

public sealed record TextSnapshot(string Text, int Anchor, int Focus, CaretAffinity Affinity = CaretAffinity.Leading) {
    public TextSelection ToSelection() => new(Text, Anchor, Focus) { Affinity = Affinity };
}

public sealed record TextComposition(TextSnapshot Baseline, (int Start, int End) Range, Seq<ImeClause> Clauses, int Revision);

public sealed record Span(string Text) {
    public Option<StyleRole> Role { get; init; }
    public HashSet<StyleState> States { get; init; }
    public Option<CultureInfo> Language { get; init; }
    public Option<Part> Part { get; init; }

    public static implicit operator Span(string text) => new(text);

    public static Seq<Span> Cut(Seq<Span> runs, Seq<int> offsets) {
        Set<int> cuts = toSet(offsets);
        return runs.Offsets(0, static (start, run) => start + run.Text.Length, (run, start) => run.Text.Length switch {
            0 => Seq<Span>(),
            1 => Seq(run),
            var length => toSeq(cuts.FindRange(start + 1, start + length - 1).Cons(start).Add(start + length)
                .Window(2, edges => run with { Text = run.Text[(edges[0] - start)..(edges[1] - start)] })),
        }).Flatten().Strict();
    }
}

public sealed record TextSelection(string Text, int Anchor, int Focus) {
    public Option<(int Start, int End)> Marked { get; init; }
    public CaretAffinity Affinity { get; init; } = CaretAffinity.Leading;
    public Seq<ImeClause> Clauses { get; init; }

    public (int Start, int End) Range => Within(Anchor, Focus);

    public bool HasSelection => Range is var (start, end) && start < end;

    public bool HasMarkedText => Marked.Exists(static range => range.Start < range.End);

    public int Length => Text.Length;

    internal static int ClampUtf16(string text, int index, bool forward = false) {
        int clamped = int.Clamp(index, 0, text.Length);
        return clamped > 0 && clamped < text.Length && char.IsLowSurrogate(text[clamped]) && char.IsHighSurrogate(text[clamped - 1])
            ? forward ? clamped + 1 : clamped - 1
            : clamped;
    }

    internal static (int Start, int End) ClampRange(string text, int first, int second) {
        int low = ClampUtf16(text, int.Min(first, second), forward: false);
        int high = ClampUtf16(text, int.Max(first, second), forward: true);
        return (low, int.Max(low, high));
    }

    private (int Start, int End) Within(int first, int second) => ClampRange(Text, first, second);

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

    public TextSelection Unmarked() => HasMarkedText || !Clauses.IsEmpty ? this with { Marked = None, Clauses = [] } : this;

    public TextSelection Inserted(string text) => Inserted(text, None);

    internal TextSelection Inserted(string text, Option<(int Start, int End)> replaced)
        => Replaced(new TextSelection(text, text.Length, text.Length), replaced, marking: false, clauses: [], affinity: None);

    public TextSelection Composed(string marked, int caret) => Composed(new TextSelection(marked, caret, caret), None);

    internal TextSelection Composed(TextSelection marked, Option<(int Start, int End)> replaced,
        Seq<ImeClause> clauses = default, Option<CaretAffinity> affinity = default)
        => Replaced(marked, replaced, marking: true, clauses, affinity);

    private TextSelection Replaced(TextSelection inserted, Option<(int Start, int End)> replaced, bool marking,
        Seq<ImeClause> explicitClauses, Option<CaretAffinity> affinity) {
        (int start, int end) = (replaced || Marked).Map(range => Within(range.Start, range.End)).IfNone(Range);
        int length = inserted.Text.Length;
        string combined = string.Concat(Text.AsSpan(..start), inserted.Text, Text.AsSpan(end..));
        int anchor = start + ClampUtf16(inserted.Text, inserted.Anchor);
        int focus = start + ClampUtf16(inserted.Text, inserted.Focus);
        Seq<ImeClause> sourceClauses = explicitClauses.IsEmpty ? inserted.Clauses : explicitClauses;
        Seq<ImeClause> projected = marking && length > 0
            ? sourceClauses.IsEmpty
                ? [new ImeClause(start, start + length, ImeClauseRole.Input)]
                : sourceClauses.Choose(clause => {
                    (int lo, int hi) = ClampRange(inserted.Text, clause.Start, clause.End);
                    return lo < hi ? Some(new ImeClause(start + lo, start + hi, clause.Role)) : None;
                }).Strict()
            : [];
        return new TextSelection(combined, anchor, focus) {
            Marked = marking && length > 0 ? Some((start, start + length)) : None,
            Affinity = affinity.IfNone(inserted.Affinity),
            Clauses = projected,
        };
    }
}

public sealed record TextEditorState(TextSelection Selection) {
    private const int MaxUndoDepth = 128;

    public Option<TextComposition> Composition { get; init; }
    public Seq<TextSnapshot> UndoHistory { get; init; }
    public Seq<TextSnapshot> RedoHistory { get; init; }
    public int Revision { get; init; }
    public Option<float> PreferredX { get; init; }
    public string BaselineText { get; init; } = Selection.Text;
    public Option<string> PendingConfirmation { get; init; }
    internal TextEditKind LastKind { get; init; }

    public bool CanUndo => !UndoHistory.IsEmpty || Composition.IsSome;

    public bool CanRedo => !RedoHistory.IsEmpty;

    public bool IsComposing => Composition.IsSome || Selection.HasMarkedText;

    public bool Dirty => !string.Equals(Selection.Text, BaselineText, StringComparison.Ordinal) || IsComposing;

    public TextSnapshot Snapshot => new(Selection.Text, Selection.Anchor, Selection.Focus, Selection.Affinity);

    public static TextEditorState From(TextSelection selection, string? baseline = null, int revision = 0)
        => new(selection) {
            BaselineText = baseline ?? selection.Text,
            Revision = revision,
            Composition = selection.Marked.Filter(static range => range.Start < range.End)
                .Map(range => new TextComposition(new TextSnapshot(selection.Text, selection.Anchor, selection.Focus, selection.Affinity),
                    range, selection.Clauses, revision)),
        };

    public static string Normalize(string text, TextRules rules) {
        string unix = text.Replace("\r\n", "\n", StringComparison.Ordinal).Replace('\r', '\n');
        return rules.Lines <= 1
            ? unix.TrimEnd('\n').Replace('\n', ' ').Replace('\u0085', ' ').Replace('\u2028', ' ').Replace('\u2029', ' ')
            : unix;
    }

    public static bool FitsLength(string text, TextRules rules) => !rules.Length.Exists(most => text.Length > most);

    public TextEditorState Synced(TextSelection external)
        => string.Equals(external.Text, Selection.Text, StringComparison.Ordinal)
            ? external == Selection ? this : this with { Selection = external, Revision = Revision + 1 }
            : From(external, external.Text, Revision + 1);

    public (TextEditorState State, bool Changed) Compose(TextSelection marked, Option<(int Start, int End)> replaced,
        Seq<ImeClause> clauses, Option<CaretAffinity> affinity, Option<int> expectedRevision, TextRules rules) {
        if (expectedRevision.Exists(rev => rev != Revision)) return (this, false);
        TextSnapshot baseline = Composition.Map(static held => held.Baseline).IfNone(() => Snapshot);
        string normalized = Normalize(marked.Text, rules);
        TextSelection prepared = normalized.Equals(marked.Text, StringComparison.Ordinal)
            ? marked
            : new TextSelection(normalized, TextSelection.ClampUtf16(normalized, marked.Anchor), TextSelection.ClampUtf16(normalized, marked.Focus)) {
                Affinity = marked.Affinity,
                Clauses = marked.Clauses,
            };
        Option<(int Start, int End)> scope = replaced.Map(range => TextSelection.ClampRange(Selection.Text, range.Start, range.End))
            | Composition.Map(static held => held.Range);
        TextSelection next = Selection.Composed(prepared, scope, clauses, affinity);
        int revision = Revision + 1;
        Option<TextComposition> composition = next.Marked.Filter(static range => range.Start < range.End)
            .Map(range => new TextComposition(baseline, range, next.Clauses, revision));
        return (this with {
            Selection = next,
            Composition = composition,
            Revision = revision,
            PreferredX = None,
            PendingConfirmation = None,
            LastKind = composition.IsSome ? TextEditKind.Composing : TextEditKind.None,
        }, true);
    }

    public (TextEditorState State, bool Accepted) Commit(string text, Option<(int Start, int End)> replaced,
        Option<int> expectedRevision, TextRules rules, bool unmark = false) {
        if (expectedRevision.Exists(rev => rev != Revision)) return (this, false);
        if (unmark && text.Length is 0) return (Settle(commit: true, rules), true);
        string normalized = Normalize(text, rules);
        Option<(int Start, int End)> scope = replaced.Map(range => TextSelection.ClampRange(Selection.Text, range.Start, range.End))
            | Composition.Map(static held => held.Range);
        if (unmark && Composition.IsSome && replaced.IsNone
            && Selection.Marked.Exists(range => string.Equals(Selection.Text[range.Start..range.End], normalized, StringComparison.Ordinal))) {
            return (Settle(commit: true, rules), true);
        }

        TextSelection next = Selection.Inserted(normalized, scope);
        if (!FitsLength(next.Text, rules)) return (this, false);
        Seq<TextSnapshot> undo = Composition.Match(
            Some: comp => Pushed(UndoHistory, comp.Baseline),
            None: () => ShouldCoalesceTyping(normalized, replaced) ? UndoHistory : Pushed(UndoHistory, Snapshot));
        return (this with {
            Selection = next,
            Composition = None,
            UndoHistory = undo,
            RedoHistory = [],
            Revision = Revision + 1,
            PreferredX = None,
            PendingConfirmation = None,
            LastKind = Composition.IsSome ? TextEditKind.Replacing
                : normalized.Length is 1 && !char.IsWhiteSpace(normalized[0]) ? TextEditKind.Typing : TextEditKind.Replacing,
        }, true);
    }

    public TextEditorState CancelComposition()
        => Composition.Match(
            Some: comp => this with {
                Selection = comp.Baseline.ToSelection(),
                Composition = None,
                Revision = Revision + 1,
                PreferredX = None,
                PendingConfirmation = None,
                LastKind = TextEditKind.None,
            },
            None: () => Selection.HasMarkedText
                ? this with { Selection = Selection.Unmarked(), Revision = Revision + 1, PreferredX = None, LastKind = TextEditKind.None }
                : this);

    public TextEditorState Settle(bool commit, TextRules rules)
        => !IsComposing
            ? this
            : commit
                ? CommitSettled(rules)
                : CancelComposition();

    private TextEditorState CommitSettled(TextRules rules) {
        TextSelection unmarked = Selection.Unmarked();
        if (!FitsLength(unmarked.Text, rules)) return CancelComposition();
        Seq<TextSnapshot> undo = Composition.Match(
            Some: comp => string.Equals(comp.Baseline.Text, unmarked.Text, StringComparison.Ordinal) ? UndoHistory : Pushed(UndoHistory, comp.Baseline),
            None: () => UndoHistory);
        return this with {
            Selection = unmarked,
            Composition = None,
            UndoHistory = undo,
            RedoHistory = Composition.IsSome ? [] : RedoHistory,
            Revision = Revision + 1,
            PreferredX = None,
            PendingConfirmation = None,
            LastKind = TextEditKind.Replacing,
        };
    }

    internal TextEditorState Delete(bool forward, bool byWord, bool toLineEnd, Option<Typeset> typeset, TextRules rules) {
        TextEditorState settled = Settle(commit: true, rules);
        TextSelection current = settled.Selection;
        (int start, int end) = current.Range;
        if (start == end) {
            if (toLineEnd) {
                (int lineStart, int lineEnd) = LineBounds(current.Text, start, current.Affinity, typeset);
                (start, end) = forward ? (start, lineEnd) : (lineStart, start);
            } else if (byWord) {
                int target = WordStep(current.Text, start, forward, typeset);
                (start, end) = (int.Min(start, target), int.Max(start, target));
            } else {
                int target = GraphemeStep(current.Text, start, forward, typeset);
                (start, end) = (int.Min(start, target), int.Max(start, target));
            }
        }

        if (start >= end) return settled;
        TextSelection next = current.Inserted("", Some((start, end)));
        bool coalesce = !IsComposing && settled.LastKind == TextEditKind.Deleting && !byWord && !toLineEnd && !current.HasSelection && !settled.UndoHistory.IsEmpty;
        return settled with {
            Selection = next,
            Composition = None,
            UndoHistory = coalesce ? settled.UndoHistory : Pushed(settled.UndoHistory, settled.Snapshot),
            RedoHistory = [],
            Revision = settled.Revision + 1,
            PreferredX = None,
            PendingConfirmation = None,
            LastKind = TextEditKind.Deleting,
        };
    }

    internal TextEditorState Move(TextMove move, bool extend, Option<Typeset> typeset, TextRules rules, int pageLines = 10) {
        TextEditorState settled = Settle(commit: true, rules);
        TextSelection current = settled.Selection;
        (int start, int end) = current.Range;
        int focus = TextSelection.ClampUtf16(current.Text, current.Focus);
        Option<CaretGeometry> caret = typeset.Map(set => set.CaretAt(focus, current.Affinity));
        bool rtl = caret.Exists(static geo => geo.IsRtl);

        (int target, CaretAffinity affinity, Option<float> nextPreferredX) = move switch {
            TextMove.Left when !extend && start < end => (rtl ? end : start, CaretAffinity.Leading, Option<float>.None),
            TextMove.Right when !extend && start < end => (rtl ? start : end, CaretAffinity.Leading, Option<float>.None),
            TextMove.Left => HorizontalStep(current.Text, focus, forward: rtl, typeset),
            TextMove.Right => HorizontalStep(current.Text, focus, forward: !rtl, typeset),
            TextMove.WordLeft => (WordStep(current.Text, focus, forward: rtl, typeset), CaretAffinity.Leading, Option<float>.None),
            TextMove.WordRight => (WordStep(current.Text, focus, forward: !rtl, typeset), CaretAffinity.Leading, Option<float>.None),
            TextMove.LineStart => (LineBounds(current.Text, focus, current.Affinity, typeset).Start, CaretAffinity.Leading, Option<float>.None),
            TextMove.LineEnd => (LineBounds(current.Text, focus, current.Affinity, typeset).End, CaretAffinity.Trailing, Option<float>.None),
            TextMove.Up => VerticalStep(current.Text, focus, current.Affinity, -1, settled.PreferredX, typeset),
            TextMove.Down => VerticalStep(current.Text, focus, current.Affinity, 1, settled.PreferredX, typeset),
            TextMove.PageUp => VerticalStep(current.Text, focus, current.Affinity, -int.Max(1, pageLines), settled.PreferredX, typeset),
            TextMove.PageDown => VerticalStep(current.Text, focus, current.Affinity, int.Max(1, pageLines), settled.PreferredX, typeset),
            TextMove.DocumentStart => (0, CaretAffinity.Leading, Option<float>.None),
            TextMove.DocumentEnd => (current.Text.Length, CaretAffinity.Trailing, Option<float>.None),
        };

        int anchor = extend ? TextSelection.ClampUtf16(current.Text, current.Anchor) : target;
        TextSelection next = current.WithRange(anchor, target, affinity);
        return settled with {
            Selection = next,
            PreferredX = nextPreferredX,
            Revision = next == current ? settled.Revision : settled.Revision + 1,
            LastKind = TextEditKind.Navigation,
        };
    }

    public TextEditorState SelectAll(TextRules rules) {
        TextEditorState settled = Settle(commit: true, rules);
        TextSelection next = settled.Selection.WithRange(0, settled.Selection.Text.Length, CaretAffinity.Trailing);
        return settled with {
            Selection = next,
            PreferredX = None,
            Revision = next == settled.Selection ? settled.Revision : settled.Revision + 1,
            LastKind = TextEditKind.Navigation,
        };
    }

    public TextEditorState SelectRange(int anchor, int focus, CaretAffinity affinity, TextRules rules) {
        TextEditorState settled = Settle(commit: true, rules);
        TextSelection next = settled.Selection.WithRange(anchor, focus, affinity);
        return settled with {
            Selection = next,
            PreferredX = None,
            Revision = next == settled.Selection ? settled.Revision : settled.Revision + 1,
            LastKind = TextEditKind.Navigation,
        };
    }

    public (TextEditorState State, bool Changed) Undo() {
        if (IsComposing) return (CancelComposition(), true);
        return UndoHistory.Last.Match(
            Some: previous => (this with {
                Selection = previous.ToSelection(),
                Composition = None,
                UndoHistory = UndoHistory.Init,
                RedoHistory = Pushed(RedoHistory, Snapshot),
                Revision = Revision + 1,
                PreferredX = None,
                PendingConfirmation = None,
                LastKind = TextEditKind.None,
            }, true),
            None: () => (this, false));
    }

    public (TextEditorState State, bool Changed) Redo() {
        if (IsComposing) return (this, false);
        return RedoHistory.Last.Match(
            Some: next => (this with {
                Selection = next.ToSelection(),
                Composition = None,
                UndoHistory = Pushed(UndoHistory, Snapshot),
                RedoHistory = RedoHistory.Init,
                Revision = Revision + 1,
                PreferredX = None,
                PendingConfirmation = None,
                LastKind = TextEditKind.None,
            }, true),
            None: () => (this, false));
    }

    public (TextEditorState State, bool Accepted) ApplySuggestion(string suggestion, TextRules rules) {
        string normalized = Normalize(suggestion, rules);
        if (!FitsLength(normalized, rules)) return (this, false);
        TextSnapshot baseline = Composition.Map(static held => held.Baseline).IfNone(() => Snapshot);
        TextSelection next = new(normalized, normalized.Length, normalized.Length) { Affinity = CaretAffinity.Trailing };
        return (this with {
            Selection = next,
            Composition = None,
            UndoHistory = Pushed(UndoHistory, baseline),
            RedoHistory = [],
            Revision = Revision + 1,
            PreferredX = None,
            PendingConfirmation = None,
            LastKind = TextEditKind.Replacing,
        }, true);
    }

    // --- [BOUNDARIES]

    private bool ShouldCoalesceTyping(string inserted, Option<(int Start, int End)> replaced)
        => LastKind == TextEditKind.Typing && inserted.Length is 1 && !char.IsWhiteSpace(inserted[0])
            && !Selection.HasSelection && replaced.IsNone && !UndoHistory.IsEmpty;

    private static Seq<TextSnapshot> Pushed(Seq<TextSnapshot> history, TextSnapshot snapshot)
        => history.Last == Some(snapshot)
            ? history
            : (history.Count >= MaxUndoDepth ? history.Tail : history).Add(snapshot);

    private static (int Offset, CaretAffinity Affinity, Option<float> PreferredX) HorizontalStep(string text, int focus, bool forward, Option<Typeset> typeset) {
        int next = GraphemeStep(text, focus, forward, typeset);
        CaretAffinity affinity = typeset.Bind(set => set.Lines.Find(line => !line.HardBreak && line.End == next && line.Start < line.End))
            .Map(_ => forward ? CaretAffinity.Trailing : CaretAffinity.Leading)
            .IfNone(CaretAffinity.Leading);
        return (next, affinity, None);
    }

    private static (int Offset, CaretAffinity Affinity, Option<float> PreferredX) VerticalStep(
        string text, int focus, CaretAffinity affinity, int deltaLines, Option<float> preferredX, Option<Typeset> typeset)
        => typeset.Filter(static set => !set.Lines.IsEmpty).Match(
            Some: set => {
                CaretGeometry current = set.CaretAt(focus, affinity);
                float targetX = preferredX.IfNone(current.Primary.Left);
                int targetLine = current.Line + deltaLines;
                if (targetLine < 0) return (0, CaretAffinity.Leading, Some(targetX));
                if (targetLine >= set.Lines.Count) return (text.Length, CaretAffinity.Trailing, Some(targetX));
                Typeset.Line line = set.Lines[targetLine];
                TextHit hit = set.HitTest(new SKPoint(targetX, line.Y + line.Metrics.Height * 0.5f));
                return (TextSelection.ClampUtf16(text, hit.Offset), hit.Affinity, Some(targetX));
            },
            None: () => deltaLines < 0 ? (0, CaretAffinity.Leading, Option<float>.None) : (text.Length, CaretAffinity.Trailing, Option<float>.None));

    internal static int GraphemeStep(string text, int offset, bool forward, Option<Typeset> typeset) {
        Seq<int> breaks = typeset.Map(static set => set.Source.GraphemeBoundaries)
            .Filter(static stops => !stops.IsEmpty)
            .IfNone(() => text.Length is 0 ? Seq(0) : Shaping.GraphemeBreaks(text));
        return forward
            ? breaks.Find(stop => stop > offset).IfNone(text.Length)
            : breaks.TakeWhile(stop => stop < offset).Last.IfNone(0);
    }

    internal static int WordStep(string text, int offset, bool forward, Option<Typeset> typeset) {
        Seq<int> breaks = typeset.Map(static set => set.Source.WordBoundaries).Filter(static stops => !stops.IsEmpty).IfNone(() => FallbackWordBreaks(text));
        return forward
            ? breaks.Find(stop => stop > offset && HasWordContent(text, offset, stop)).IfNone(text.Length)
            : breaks.TakeWhile(stop => stop < offset).Rev().Find(stop => HasWordContent(text, stop, offset)).IfNone(0);
    }

    internal static (int Start, int End) WordBounds(string text, int offset, Option<Typeset> typeset) {
        Seq<int> breaks = typeset.Map(static set => set.Source.WordBoundaries).Filter(static stops => !stops.IsEmpty).IfNone(() => FallbackWordBreaks(text));
        int clamped = TextSelection.ClampUtf16(text, offset);
        int start = breaks.TakeWhile(stop => stop <= clamped).Last.IfNone(0);
        int end = breaks.Find(stop => stop > clamped).IfNone(text.Length);
        return (start, end);
    }

    internal static (int Start, int End) LineBounds(string text, int offset, CaretAffinity affinity, Option<Typeset> typeset)
        => typeset.Filter(static set => !set.Lines.IsEmpty).Match(
            Some: set => {
                Typeset.Line line = set.Lines[set.CaretAt(offset, affinity).Line];
                int end = line.HardBreak
                    ? Enumerable.Range(line.Start, line.End - line.Start).Reverse().TakeWhile(index => Paragraph.IsHardBreakChar(text, index)).DefaultIfEmpty(line.End).Last()
                    : line.End;
                return (line.Start, end);
            },
            None: () => {
                int clamped = TextSelection.ClampUtf16(text, offset);
                int start = clamped > 0 ? text.LastIndexOf('\n', clamped - 1) + 1 : 0;
                int newline = text.IndexOf('\n', clamped);
                int end = newline >= 0 ? newline : text.Length;
                return (start, end);
            });

    private static bool HasWordContent(string text, int start, int end)
        => Enumerable.Range(int.Clamp(start, 0, text.Length), int.Max(0, int.Clamp(end, 0, text.Length) - int.Clamp(start, 0, text.Length)))
            .Any(index => !char.IsWhiteSpace(text[index]));

    private static Seq<int> FallbackWordBreaks(string text)
        => text.Length is 0
            ? Seq(0)
            : toSeq(Enumerable.Range(0, text.Length)
                .Where(index => index is 0 || char.IsWhiteSpace(text[index]) != char.IsWhiteSpace(text[index - 1])
                    || char.IsPunctuation(text[index]) != char.IsPunctuation(text[index - 1]))
                .Append(text.Length)).Strict();
}

public sealed record Halo(ColorValue Color, float Width, float Blur);

public sealed record TextFace : Monoid<TextFace> {
    public static TextFace Empty { get; } = new();

    public static TextFace Tabular { get; } = new() { Features = HashMap((Tag.Parse("tnum"), 1u)) };

    [SetsRequiredMembers]
    public TextFace() { }

    private TextFace(Unit _) { }

    public required Option<string> Family { get; init; }
    public Seq<string> FallbackFamilies { get; init; }
    public required Option<float> Size { get; init; }
    public required Option<SKFontStyleWeight> Weight { get; init; }
    public required Option<SKFontStyleWidth> Width { get; init; }
    public required Option<bool> Italic { get; init; }
    public required HashMap<Tag, float> Variations { get; init; }
    public required Option<float> LetterSpacing { get; init; }
    public required Option<float> LineHeight { get; init; }
    public required Option<UnderlineStyle> Underline { get; init; }
    public required Option<StrikeThroughStyle> StrikeThrough { get; init; }
    public required Option<FontVariant> Variant { get; init; }
    public required HashMap<Tag, uint> Features { get; init; }
    public required HashMap<ushort, ColorValue> Palette { get; init; }
    public required Option<ColorValue> Background { get; init; }
    public required Option<Halo> Halo { get; init; }
    public required Option<float> Stroked { get; init; }
    public required Option<char> Replacement { get; init; }
    public required Option<TextDirection> Direction { get; init; }

    public TextFace Combine(TextFace rhs)
        => new(unit) {
            Family = rhs.Family | Family,
            FallbackFamilies = rhs.FallbackFamilies.IsEmpty ? FallbackFamilies : FallbackFamilies.IsEmpty ? rhs.FallbackFamilies
                : toSeq((rhs.FallbackFamilies + FallbackFamilies).AsEnumerable().Distinct(StringComparer.OrdinalIgnoreCase)).Strict(),
            Size = rhs.Size | Size,
            Weight = rhs.Weight | Weight,
            Width = rhs.Width | Width,
            Italic = rhs.Italic | Italic,
            Variations = Variations.Union(rhs.Variations, static (_, _, stated) => stated),
            LetterSpacing = rhs.LetterSpacing | LetterSpacing,
            LineHeight = rhs.LineHeight | LineHeight,
            Underline = rhs.Underline | Underline,
            StrikeThrough = rhs.StrikeThrough | StrikeThrough,
            Variant = rhs.Variant | Variant,
            Features = Features.Union(rhs.Features, static (_, _, stated) => stated),
            Palette = Palette.Union(rhs.Palette, static (_, _, stated) => stated),
            Background = rhs.Background | Background,
            Halo = rhs.Halo | Halo,
            Stroked = rhs.Stroked | Stroked,
            Replacement = rhs.Replacement | Replacement,
            Direction = rhs.Direction | Direction,
        };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class SeqOffsets {
    extension<T>(Seq<T> items) {
        internal Seq<TResult> Offsets<TAt, TResult>(TAt seed, Func<TAt, T, TAt> step, Func<T, TAt, TResult> join) => items.Zip(items.Scan(seed, step), join);
    }
}

internal static class TextInfoLists {
    extension(TextInfo text) {
        internal string Listed(Seq<string> items) => string.Join($"{text.ListSeparator} ", items);
    }
}
