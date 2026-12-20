using System.Diagnostics.CodeAnalysis;
using System.Globalization;
using HarfBuzzSharp;
using ICU4N.Text;
using Rasm.Presentation.Editing.Properties;
using Rasm.Presentation.Media;
using Rasm.Presentation.Parts;
using Rasm.Presentation.Styling;
using SkiaSharp;
using SuperLinq;
using Topten.RichTextKit;

namespace Rasm.Presentation.Typography;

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
    Backspace,
    ForwardDelete,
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
    public TextSelection(string text) : this(text, text.Length, text.Length) { }

    public Option<(int Start, int End)> Marked { get; init; }
    public CaretAffinity Affinity { get; init; } = CaretAffinity.Leading;
    public Seq<ImeClause> Clauses { get; init; }

    public (int Start, int End) Range => ClampRange(Text, Anchor, Focus);

    internal TextSnapshot Snapshot => new(Text, Anchor, Focus, Affinity);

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

public sealed record TextEditorState(TextSelection Selection, string BaselineText) {
    private const int MaxUndoDepth = 128;

    public TextEditorState(TextSelection selection) : this(selection, selection.Text) { }

    public Option<TextComposition> Composition { get; init; }
    public Seq<TextSnapshot> UndoHistory { get; init; }
    public Seq<TextSnapshot> RedoHistory { get; init; }
    public int Revision { get; init; }
    public Option<float> PreferredX { get; init; }
    public Option<string> PendingConfirmation { get; init; }
    internal TextEditKind LastKind { get; init; }

    public bool CanUndo => !UndoHistory.IsEmpty || IsComposing;

    public bool CanRedo => !IsComposing && !RedoHistory.IsEmpty;

    public bool IsComposing => Composition.IsSome || Selection.HasMarkedText;

    public bool Dirty => !string.Equals(Selection.Text, BaselineText, StringComparison.Ordinal) || IsComposing;

    public TextSnapshot Snapshot => Selection.Snapshot;

    public static TextEditorState From(TextSelection selection, string? baseline = null, int revision = 0)
        => new(selection, baseline ?? selection.Text) {
            Revision = revision,
            Composition = selection.Marked.Filter(static range => range.Start < range.End)
                .Map(range => new TextComposition(selection.Snapshot, range, selection.Clauses, revision)),
        };

    public static string Normalize(string text, TextRules rules)
        => rules.Lines <= 1 ? text.TrimEnd('\r', '\n').ReplaceLineEndings(" ") : text.ReplaceLineEndings("\n");

    public static bool FitsLength(string text, TextRules rules) => !rules.Length.Exists(most => text.Length > most);

    public TextEditorState Synced(TextSelection external)
        => string.Equals(external.Text, Selection.Text, StringComparison.Ordinal)
            ? external == Selection ? this : this with { Selection = external, Revision = Revision + 1 }
            : From(external, revision: Revision + 1);

    public (TextEditorState State, bool Changed) Compose(TextSelection marked, Option<(int Start, int End)> replaced,
        Seq<ImeClause> clauses, Option<CaretAffinity> affinity, Option<int> expectedRevision, TextRules rules)
        => expectedRevision.Exists(revision => revision != Revision)
            ? (this, false)
            : (Advanced(Selection.Replaced(marked with {
                Text = Normalize(marked.Text, rules),
                Affinity = affinity.IfNone(marked.Affinity),
                Clauses = clauses.IsEmpty ? marked.Clauses : clauses,
            }, replaced || Composition.Map(static held => held.Range), marking: true)), true);

    public (TextEditorState State, bool Accepted) Commit(string text, Option<(int Start, int End)> replaced,
        Option<int> expectedRevision, TextRules rules, bool unmark = false) {
        string normalized = Normalize(text, rules);
        return (expectedRevision.Exists(revision => revision != Revision), unmark) switch {
            (true, _) => (this, false),
            (false, true) when text.Length is 0 || (replaced.IsNone && Composition.Exists(held =>
                Selection.Text.AsSpan(held.Range.Start..held.Range.End).SequenceEqual(normalized))) => (Settle(commit: true, rules), true),
            (false, _) => Accepted(Selection.Replaced(new TextSelection(normalized), replaced || Composition.Map(static held => held.Range), marking: false),
                rules, !IsComposing && replaced.IsNone && !Selection.HasSelection && normalized is [var glyph] && !char.IsWhiteSpace(glyph)
                    ? TextEditKind.Typing : TextEditKind.None),
        };
    }

    public (TextEditorState State, bool Accepted) ApplySuggestion(string suggestion, TextRules rules)
        => Accepted(new TextSelection(Normalize(suggestion, rules)) { Affinity = CaretAffinity.Trailing }, rules, TextEditKind.None);

    public TextEditorState CancelComposition()
        => IsComposing ? Advanced(Composition.Map(static held => held.Baseline.ToSelection()).IfNone(Selection.Unmarked)) : this;

    public TextEditorState Settle(bool commit, TextRules rules)
        => (IsComposing, commit) switch {
            (false, _) => this,
            (true, true) when FitsLength(Selection.Text, rules) => Advanced(Selection.Unmarked()) with {
                UndoHistory = Composition.Filter(held => !string.Equals(held.Baseline.Text, Selection.Text, StringComparison.Ordinal))
                    .Map(held => Pushed(UndoHistory, held.Baseline)).IfNone(UndoHistory),
                RedoHistory = Composition.IsSome ? [] : RedoHistory,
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
        TextEditKind kind = (start == end && !byWord && !toLineEnd, forward) switch {
            (true, true) => TextEditKind.ForwardDelete,
            (true, false) => TextEditKind.Backspace,
            (false, _) => TextEditKind.None,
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

    public TextEditorState SelectAll(TextRules rules) {
        TextEditorState settled = Settle(commit: true, rules);
        return settled.Navigated(settled.Selection.WithRange(0, settled.Selection.Length, CaretAffinity.Trailing));
    }

    public TextEditorState SelectRange(int anchor, int focus, CaretAffinity affinity, TextRules rules) {
        TextEditorState settled = Settle(commit: true, rules);
        return settled.Navigated(settled.Selection.WithRange(anchor, focus, affinity));
    }

    public (TextEditorState State, bool Changed) Undo()
        => IsComposing ? (CancelComposition(), true) : UndoHistory.Last.Map(previous => (Advanced(previous.ToSelection()) with {
            UndoHistory = UndoHistory.Init,
            RedoHistory = Pushed(RedoHistory, Snapshot),
        }, true)).IfNone((this, false));

    public (TextEditorState State, bool Changed) Redo()
        => IsComposing ? (this, false) : RedoHistory.Last.Map(next => (Advanced(next.ToSelection()) with {
            UndoHistory = Pushed(UndoHistory, Snapshot),
            RedoHistory = RedoHistory.Init,
        }, true)).IfNone((this, false));

    // --- [TRANSITIONS]

    internal TextEditorState Navigated(TextSelection selection, Option<float> preferredX = default)
        => this with {
            Selection = selection,
            PreferredX = preferredX,
            Revision = selection == Selection ? Revision : Revision + 1,
            LastKind = TextEditKind.Navigation,
        };

    private TextEditorState Advanced(TextSelection next)
        => this with {
            Selection = next,
            Composition = next.Marked.Map(range => new TextComposition(BeforeEdit, range, next.Clauses, Revision + 1)),
            Revision = Revision + 1,
            PreferredX = None,
            PendingConfirmation = None,
            LastKind = TextEditKind.None,
        };

    private TextSnapshot BeforeEdit => Composition.Map(static held => held.Baseline).IfNone(() => Snapshot);

    private (TextEditorState State, bool Accepted) Accepted(TextSelection next, TextRules rules, TextEditKind kind)
        => FitsLength(next.Text, rules) ? (Saved(next, kind), true) : (this, false);

    private TextEditorState Saved(TextSelection next, TextEditKind kind)
        => Advanced(next) with {
            UndoHistory = kind is not TextEditKind.None && kind == LastKind && !UndoHistory.IsEmpty ? UndoHistory : Pushed(UndoHistory, BeforeEdit),
            RedoHistory = [],
            LastKind = kind,
        };

    private static Seq<TextSnapshot> Pushed(Seq<TextSnapshot> history, TextSnapshot snapshot)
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

    private static Seq<int> WordBreaks(string text, Option<Typeset> typeset)
        => typeset.Filter(set => set.Source.Length == text.Length).Map(static set => set.Source.WordBoundaries).IfNone(() => {
            BreakIterator words = BreakIterator.GetWordInstance(CultureInfo.InvariantCulture);
            words.SetText(text);
            return toSeq(SuperEnumerable.Generate(words.First(), _ => words.Next()).TakeWhile(static next => next != BreakIterator.Done)).Strict();
        });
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
