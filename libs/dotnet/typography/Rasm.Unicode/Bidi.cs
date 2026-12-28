using System.Collections.Generic;
using System.ComponentModel;
using System.Globalization;
using Meziantou.Framework;

namespace Rasm.Unicode;

// --- [TYPES] ---------------------------------------------------------------------------

public enum TextDirection {
    Auto,
    LeftToRight,
    RightToLeft,
}

[Description("Direction of each paragraph and character of a text, by the Unicode Bidirectional Algorithm")]
public sealed class Bidi {
    private const char PopDirectionalIsolate = '\u2069';

    private readonly string _text;
    private readonly int _start;
    private readonly byte[] _levels;
    private readonly int[] _ends;
    private readonly byte[] _bases;
    private readonly bool _leftToRight;

    [Description("Auto takes the direction of the first letter that has one, and that of the culture where none has. Isolates are parts that keep a direction of their own, in order and apart from each other")]
    public Bidi(string text, CultureInfo culture, TextDirection direction = TextDirection.Auto, Seq<(int Start, int End, TextDirection Direction)> isolates = default) {
        (_text, _levels) = (text, new byte[text.Length]);
        _ends = [.. Enumerable.Range(1, int.Max(0, text.Length - 1))
            .Where(end => IsSeparator(text[end - 1]) && (text[end - 1] is not '\r' || text[end] is not '\n')), text.Length];
        _bases = [.. _ends.Prepend(0).Zip(_ends, (first, end) => Resolved(first, end, culture, direction, isolates))];
        _leftToRight = !_levels.AsSpan().ContainsAnyExcept((byte)0) && !_bases.AsSpan().ContainsAnyExcept((byte)0);
    }

    private Bidi(Bidi whole, int start, byte[] levels) => (_text, _ends, _bases, _start, _levels) = (whole._text, whole._ends, whole._bases, start, levels);

    private static bool IsSeparator(char value) => UnicodeProperties.GetBidiClass(value) is UnicodeBidirectionalCategory.ParagraphSeparator;

    // --- [RESOLUTION]

    private byte Resolved(int first, int end, CultureInfo culture, TextDirection direction, Seq<(int Start, int End, TextDirection Direction)> isolates) {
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
        string marked = spans.Fold(_text[first..end], static (text, span) => text.Insert(span.Open, char.ToString(span.Mark)).Insert(span.Close, char.ToString(PopDirectionalIsolate)));
        byte[] levels = new byte[marked.Length];
        int level = UnicodeBidi.ResolveLevels(marked, direction switch {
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

    // --- [LEVELS]

    public static TextDirection Direction(byte level) => (level & 1) is 1 ? TextDirection.RightToLeft : TextDirection.LeftToRight;

    public TextDirection ParagraphDirection(int offset) => Direction(ParagraphLevel(offset));

    public byte LevelAt(int offset) => _levels[offset - _start];

    [Description("Levels of one line of a paragraph, where the spaces that end it go to its end")]
    public Bidi Line(int start, int end) {
        if (_leftToRight)
            return this;
        byte[] levels = _levels[(start - _start)..(end - _start)];
        UnicodeBidi.ResetLineLevels(_text.AsSpan(start..end), ParagraphLevel(start), levels);
        return new(this, start, levels);
    }

    [Description("Parts of a range that share a level, as written. VisualOrder puts them in the order they are drawn")]
    public Seq<(int Start, int End, byte Level)> Runs(int start, int end) {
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
