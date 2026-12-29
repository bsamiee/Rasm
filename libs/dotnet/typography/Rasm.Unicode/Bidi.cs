using System.Collections.Generic;
using System.Globalization;
using Meziantou.Framework;

namespace Rasm.Unicode;

// --- [TYPES] ---------------------------------------------------------------------------

public enum TextDirection {
    Auto,
    LeftToRight,
    RightToLeft,
}

public sealed class Bidi {
    private const char PopDirectionalIsolate = '\u2069';

    private readonly string _text;
    private readonly int _start;
    private readonly byte[] _levels;
    private readonly int[] _ends;
    private readonly byte[] _bases;
    private readonly bool _leftToRight;

    public Bidi(string text, CultureInfo culture, TextDirection direction = TextDirection.Auto, Seq<(int Start, int End, TextDirection Direction)> isolates = default) {
        (_text, _levels) = (text, new byte[text.Length]);
        if (isolates.IsEmpty && (direction is TextDirection.LeftToRight || (direction is TextDirection.Auto && !culture.TextInfo.IsRightToLeft))
            && !UnicodeBidi.MayRequireBidi(text)) {
            (_ends, _bases, _leftToRight) = ([text.Length], [0], true);
            return;
        }

        _ends = [.. Enumerable.Range(1, int.Max(0, text.Length - 1))
            .Where(end => IsSeparator(text[end - 1]) && (text[end - 1] is not '\r' || text[end] is not '\n')), text.Length];
        _bases = [.. _ends.Prepend(0).Zip(_ends, (first, end) => Resolved(first, end, culture, direction, isolates))];
        _leftToRight = !_levels.AsSpan().ContainsAnyExcept((byte)0) && !_bases.AsSpan().ContainsAnyExcept((byte)0);
    }

    private Bidi(Bidi whole, int start, byte[] levels) => (_text, _ends, _bases, _start, _levels) = (whole._text, whole._ends, whole._bases, start, levels);

    private static bool IsSeparator(char value) => UnicodeProperties.GetBidiClass(value) is UnicodeBidirectionalCategory.ParagraphSeparator;

    // --- [RESOLUTION]

    private byte Resolved(int first, int end, CultureInfo culture, TextDirection direction, Seq<(int Start, int End, TextDirection Direction)> isolates) {
        if (isolates.IsEmpty)
            return Resolve(_text.AsSpan(first..end), _levels.AsSpan(first..end));
        int last = end;
        while (last > first && IsSeparator(_text[last - 1]))
            last--;
        Seq<(int Open, int Close, char Mark)> spans = isolates.Filter(run => run.Start < last && run.End > first).Map((run, index) => (
            Open: int.Max(run.Start, first) - first + 2 * index, Close: int.Min(run.End, last) - first + 2 * index + 1,
            Mark: run.Direction switch {
                TextDirection.LeftToRight => '\u2066',
                TextDirection.RightToLeft => '\u2067',
                TextDirection.Auto => '\u2068',
            })).Strict();
        if (spans.IsEmpty)
            return Resolve(_text.AsSpan(first..end), _levels.AsSpan(first..end));
        Seq<(int At, char Mark)> marks = spans.Bind(static span => Seq((span.Open, span.Mark), (span.Close, PopDirectionalIsolate))).Strict();
        string marked = string.Create(end - first + marks.Count, (Text: _text.AsMemory(first..end), Marks: marks), static (target, input) => {
            ReadOnlySpan<char> remaining = input.Text.Span;
            int offset = 0;
            foreach ((int at, char mark) in input.Marks) {
                remaining[..(at - offset)].CopyTo(target[offset..]);
                remaining = remaining[(at - offset)..];
                target[at] = mark;
                offset = at + 1;
            }

            remaining.CopyTo(target[offset..]);
        });
        byte[] levels = new byte[marked.Length];
        byte level = Resolve(marked, levels);
        int source = 0;
        foreach (int mark in marks.Map(static mark => mark.At).Add(levels.Length)) {
            levels.AsSpan(source..mark).CopyTo(_levels.AsSpan(first));
            (first, source) = (first + mark - source, mark + 1);
        }

        return level;

        byte Resolve(ReadOnlySpan<char> text, Span<byte> destination)
            => (byte)UnicodeBidi.ResolveLevels(text, direction switch {
                TextDirection.LeftToRight => UnicodeBidiDirection.LeftToRight,
                TextDirection.RightToLeft => UnicodeBidiDirection.RightToLeft,
                TextDirection.Auto when culture.TextInfo.IsRightToLeft && UnicodeBidi.GetParagraphLevel($"{text}{PopDirectionalIsolate}\u200F") is 1 => UnicodeBidiDirection.RightToLeft,
                TextDirection.Auto => UnicodeBidiDirection.Auto,
            }, destination);
    }

    // --- [LEVELS]

    public static TextDirection Direction(byte level) => (level & 1) is 1 ? TextDirection.RightToLeft : TextDirection.LeftToRight;

    public TextDirection ParagraphDirection(int offset) => Direction(ParagraphLevel(offset));

    public byte LevelAt(int offset) => _levels[offset - _start];

    public Bidi Line(int start, int end) {
        if (_leftToRight)
            return this;
        byte[] levels = _levels[(start - _start)..(end - _start)];
        UnicodeBidi.ResetLineLevels(_text.AsSpan(start..end), ParagraphLevel(start), levels);
        return new(this, start, levels);
    }

    public Seq<(int Start, int End, byte Level)> Runs(int start, int end) {
        if (_leftToRight && start < end)
            return [(start, end, 0)];
        List<(int Start, int End, byte Level)> runs = [];
        ReadOnlySpan<byte> levels = _levels.AsSpan((start - _start)..(end - _start));
        while (!levels.IsEmpty) {
            int count = levels.IndexOfAnyExcept(levels[0]) switch { < 0 => levels.Length, var next => next };
            runs.Add((start, start + count, levels[0]));
            start += count;
            levels = levels[count..];
        }

        return toSeq(runs).Strict();
    }

    private byte ParagraphLevel(int offset)
        => _bases[int.Min(System.Array.BinarySearch(_ends, offset + 1) switch { < 0 and var next => ~next, var exact => exact }, _bases.Length - 1)];
}
