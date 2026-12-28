using System.Collections.Generic;
using System.Globalization;
using System.Text;
using Meziantou.Framework;
using Rasm.Traversals;
using SuperLinq;

namespace Rasm.Typography;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class Bidi {
    private const char PopDirectionalIsolate = '\u2069';

    private readonly string _text;
    private readonly byte[] _levels;
    private readonly int[] _ends;
    private readonly byte[] _bases;

    internal ReadOnlyMemory<byte> Levels => _levels;
    internal bool IsLeftToRight { get; }
    internal byte BaseLevel => _bases[0];

    internal Bidi(string text, TextDirection requested, CultureInfo culture, Seq<(int Start, int Length, TextStyle Style)> styles = default) {
        (_text, _levels) = (text, new byte[text.Length]);
        Seq<(int Start, int End, TextDirection Direction)> isolates = toSeq(styles
            .Filter(run => run.Style.Direction is not TextDirection.Auto && run.Style.Direction != requested).AsEnumerable()
            .Segment(static (run, before, _) => run.Start != before.Start + before.Length || run.Style.Direction != before.Style.Direction || run.Style.Group != before.Style.Group)
            .Select(static joined => (joined[0].Start, joined[^1].Start + joined[^1].Length, joined[0].Style.Direction))).Strict();
        _ends = [.. Enumerable.Range(1, int.Max(0, text.Length - 1))
            .Where(end => IsSeparator(text[end - 1]) && (text[end - 1] is not '\r' || text[end] is not '\n')), text.Length];
        _bases = [.. _ends.Prepend(0).Zip(_ends, (first, end) => Resolved(first, end, isolates, requested, culture))];
        IsLeftToRight = !_levels.AsSpan().ContainsAnyExcept((byte)0) && !_bases.AsSpan().ContainsAnyExcept((byte)0);
    }

    private static bool IsSeparator(char value) => UnicodeProperties.GetBidiClass(value) is UnicodeBidirectionalCategory.ParagraphSeparator;

    // --- [LEVELS]

    private byte Resolved(int first, int end, Seq<(int Start, int End, TextDirection Direction)> isolates, TextDirection requested, CultureInfo culture) {
        int last = end;
        while (last > first && IsSeparator(_text[last - 1]))
            last--;
        Seq<(int Open, int Close, char Mark)> spans = isolates.Filter(run => run.Start < last && run.End > first).Map((run, index) => (
            Open: int.Max(run.Start, first) - first + 2 * index, Close: int.Min(run.End, last) - first + 2 * index + 1,
            Mark: run.Direction is TextDirection.LeftToRight ? '\u2066' : '\u2067')).Strict();
        string marked = spans.Fold(_text[first..end], static (text, span) => text.Insert(span.Open, char.ToString(span.Mark)).Insert(span.Close, char.ToString(PopDirectionalIsolate)));
        byte[] levels = new byte[marked.Length];
        int level = UnicodeBidi.ResolveLevels(marked, requested switch {
            TextDirection.LeftToRight => UnicodeBidiDirection.LeftToRight,
            TextDirection.RightToLeft => UnicodeBidiDirection.RightToLeft,
            TextDirection.Auto when culture.TextInfo.IsRightToLeft && UnicodeBidi.GetParagraphLevel($"{marked}{PopDirectionalIsolate}\u200F") is 1 => UnicodeBidiDirection.RightToLeft,
            TextDirection.Auto => UnicodeBidiDirection.Auto,
        }, levels);
        int source = 0;
        foreach (int mark in spans.Bind(static span => Seq(span.Open, span.Close)).Add(levels.Length)) {
            levels.AsSpan(source..mark).CopyTo(_levels.AsSpan(first));
            (first, source) = (first + mark - source, mark + 1);
        }

        return (byte)level;
    }

    internal byte LevelAt(int offset) => _bases[int.Min(_ends.UpperBound(offset), _bases.Length - 1)];

    internal byte[] LineLevels(int start, int end) {
        byte[] line = _levels[start..end];
        UnicodeBidi.ResetLineLevels(_text.AsSpan(start..end), LevelAt(start), line);
        return line;
    }

    // --- [ORDER]

    internal static TextDirection Direction(byte level) => (level & 1) is 1 ? TextDirection.RightToLeft : TextDirection.LeftToRight;

    internal static Seq<(int Start, int End, byte Level)> Segments(ReadOnlySpan<byte> levels, int start) {
        List<(int Start, int End, byte Level)> runs = [];
        while (!levels.IsEmpty) {
            byte level = levels[0];
            int count = levels.IndexOfAnyExcept(level) switch { < 0 => levels.Length, var next => next };
            runs.Add((start, start + count, level));
            start += count;
            levels = levels[count..];
        }

        return toSeq(runs).Strict();
    }

    internal static Seq<T> VisualOrder<T>(Seq<T> logical, Func<T, byte> levelOf) {
        if (logical.Count <= 1)
            return logical;
        int[] visual = new int[logical.Count];
        UnicodeBidi.GetVisualOrder([.. logical.Map(levelOf)], visual);
        return toSeq(visual).Map(index => logical[index]).Strict();
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class VisualOrder {
    private enum LetterForm { Isolated, Final, Initial, Medial }

    private sealed record Character(int Start, int End, string Shown, bool EndsLine);

    private static readonly FrozenDictionary<(string Letters, LetterForm Form), string> s_forms =
        Seq(UnicodeBlocks.ArabicPresentationFormsA, UnicodeBlocks.ArabicPresentationFormsB)
            .Bind(static block => toSeq(Enumerable.Sequence(block.Range.Start, block.Range.End, 1)))
            .Choose(Presented)
            .ToFrozenDictionary(static row => (row.Letters, row.Form), static row => row.Shown);

    public static string Of(string text, CultureInfo culture, TextDirection direction = TextDirection.Auto) {
        Bidi bidi = new(text, direction, culture);
        LanguageExt.HashSet<int> starts = toHashSet(TextBoundaries.Graphemes(text));
        return string.Concat(Shaped(text, bidi.Levels).AsEnumerable()
            .Segment(character => starts.Contains(character.Start) && character.Shown.Length > 0)
            .Segment(static (_, before, _) => before[0].EndsLine)
            .Select(line => Ordered(toSeq(line).Strict(), bidi)));
    }

    // --- [ORDER]

    private static string Ordered(Seq<IReadOnlyList<Character>> line, Bidi bidi) {
        (Seq<IReadOnlyList<Character>> ends, Seq<IReadOnlyList<Character>> cells) = line.Partition(static cell => cell[0].EndsLine);
        byte[] levels = cells.IsEmpty ? [] : bidi.LineLevels(cells[0][0].Start, cells[^1][^1].End);
        return string.Concat((Bidi.VisualOrder(cells, cell => levels[cell[0].Start - cells[0][0].Start]) + ends)
            .Bind(static cell => toSeq(cell)).Map(static character => character.Shown));
    }

    // --- [LETTERS]

    private static Seq<Character> Shaped(string text, ReadOnlyMemory<byte> levels) {
        Seq<Rune> runes = toSeq(text.EnumerateRunes()).Strict();
        Seq<(Rune Rune, int At)> placed = runes.Zip(runes.Scan(0, static (at, rune) => at + rune.Utf16SequenceLength), static (rune, at) => (Rune: rune, At: at)).Strict();
        Seq<(Rune Rune, int At)> letters = placed.Filter(static row => Joining(row.Rune) is not UnicodeJoiningType.Transparent).Strict();
        Seq<(Rune First, Rune Next)> pairs = letters.Zip(letters.Tail, static (first, next) => (First: first.Rune, Next: next.Rune)).Strict();
        Seq<bool> joined = [false, .. pairs.Map(static pair => Joins(pair.First, pair.Next)), false];
        Seq<bool> ligated = [false, .. pairs.Map(static pair => Ligates(pair.First.Value, pair.Next.Value)), false];
        HashMap<int, string> shapes = toHashMap(letters.Map((letter, index) => (letter.At, (ligated[index], ligated[index + 1]) switch {
            (true, _) => "",
            (_, true) => Shape($"{letter.Rune}{letters[index + 1].Rune}", joined[index], after: false),
            (false, false) => Shape($"{letter.Rune}", joined[index], joined[index + 1]),
        })));
        return placed.Map(row => new Character(
            row.At,
            row.At + row.Rune.Utf16SequenceLength,
            UnicodeProperties.IsDefaultIgnorable(row.Rune.Value) ? ""
                : Bidi.Direction(levels.Span[row.At]) is TextDirection.RightToLeft && UnicodeProperties.TryGetBidiMirroringGlyph(row.Rune.Value, out int mirrored)
                    ? char.ConvertFromUtf32(mirrored)
                    : shapes.Find(row.At).IfNone(() => $"{row.Rune}"),
            UnicodeProperties.GetBidiClass(row.Rune.Value) is UnicodeBidirectionalCategory.ParagraphSeparator)).Strict();
    }

    private static string Shape(string letters, bool before, bool after)
        => s_forms.GetValueOrDefault((letters, (before, after) switch {
            (false, false) => LetterForm.Isolated,
            (true, false) => LetterForm.Final,
            (false, true) => LetterForm.Initial,
            (true, true) => LetterForm.Medial,
        }), letters);

    private static UnicodeJoiningType Joining(Rune rune) => UnicodeProperties.GetJoiningType(rune.Value);

    private static bool Joins(Rune first, Rune next)
        => Joining(first) is UnicodeJoiningType.DualJoining or UnicodeJoiningType.LeftJoining or UnicodeJoiningType.JoinCausing
            && Joining(next) is UnicodeJoiningType.DualJoining or UnicodeJoiningType.RightJoining or UnicodeJoiningType.JoinCausing;

    private static bool Ligates(int first, int next)
        => UnicodeProperties.GetJoiningGroup(first) is UnicodeJoiningGroup.Lam && UnicodeProperties.GetJoiningGroup(next) is UnicodeJoiningGroup.Alef;

    private static Option<(string Letters, LetterForm Form, string Shown)> Presented(int code)
        => Unicode.GetCharacterInfo(new Rune(code))?.DecompositionMapping?.Split(' ') is [var tag, .. var held]
            && Enum.TryParse(tag.AsSpan().Trim("<>"), ignoreCase: true, out LetterForm form)
            && toSeq(held).Map(static letter => int.Parse(letter, NumberStyles.HexNumber, CultureInfo.InvariantCulture)).Strict() is var letters
            && (letters.Count is 1 || (letters.Count is 2 && Ligates(letters[0], letters[1])))
                ? Some((string.Concat(letters.Map(char.ConvertFromUtf32)), form, char.ConvertFromUtf32(code)))
                : None;
}
