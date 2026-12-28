using System.Collections.Generic;
using System.Globalization;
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
    internal TextDirection BaseDirection => Direction(BaseLevel);

    internal Bidi(string text, TextDirection requested, CultureInfo culture, Seq<(int Start, int Length, TextStyle Style)> styles = default) {
        (_text, _levels) = (text, new byte[text.Length]);
        Seq<(int Start, int End, TextDirection Direction)> isolates = toSeq(styles
            .Filter(run => run.Style.TextDirection is not TextDirection.Auto && run.Style.TextDirection != requested).AsEnumerable()
            .Segment(static (run, before, _) => run.Start != before.Start + before.Length || run.Style.TextDirection != before.Style.TextDirection || run.Style.Group != before.Style.Group)
            .Select(static joined => (joined[0].Start, joined[^1].Start + joined[^1].Length, joined[0].Style.TextDirection))).Strict();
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
