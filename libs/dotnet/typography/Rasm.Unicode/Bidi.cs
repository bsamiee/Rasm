using System.Collections.Generic;
using System.Globalization;
using System.Text;
using Meziantou.Framework;

namespace Rasm.Unicode;

// --- [TYPES] ---------------------------------------------------------------------------

public enum TextDirection {
    Auto,
    LeftToRight,
    RightToLeft,
}

public sealed class Bidi {
    private readonly string _text;
    private readonly int _start;
    private readonly byte[] _levels;
    private readonly Seq<int> _ends;
    private readonly byte[] _bases;
    internal bool LeftToRight { get; }

    public Bidi(string text, CultureInfo culture, TextDirection direction = TextDirection.Auto, Seq<(int Start, int End, TextDirection Direction)> isolates = default) {
        _text = text;
        bool rtl = direction is TextDirection.Auto && culture.TextInfo.IsRightToLeft;
        if (isolates.IsEmpty && !rtl && direction is not TextDirection.RightToLeft && !UnicodeBidi.MayRequireBidi(text)) {
            (_ends, _bases, _levels, LeftToRight) = ([text.Length], [0], [], true);
            return;
        }

        _levels = new byte[text.Length];
        _ends = TextBoundaries.Ends(text, Separator);
        _bases = [.. 0.Cons(_ends).Zip(_ends, Resolved)];
        LeftToRight = !_levels.AsSpan().ContainsAnyExcept((byte)0) && !_bases.AsSpan().ContainsAnyExcept((byte)0);

        byte Resolved(int first, int end) {
            int last = end;
            while (last > first && Separator(text, last - 1))
                last--;
            Seq<(int At, char Mark)> marks = isolates.IsEmpty ? [] : [.. from run in isolates.AsEnumerable()
                let open = int.Max(first, run.Start)
                let close = int.Min(last, run.End)
                where open < close
                orderby run.Start, run.End descending
                from mark in new[] {
                    (At: open > first && char.IsSurrogatePair(text, open - 1) ? open - 1 : open, Mark: run.Direction switch {
                        TextDirection.LeftToRight => '\u2066',
                        TextDirection.RightToLeft => '\u2067',
                        TextDirection.Auto => '\u2068',
                    }),
                    (At: close < last && char.IsSurrogatePair(text, close - 1) ? close + 1 : close, Mark: '\u2069'),
                }
                orderby mark.At
                select mark];
            if (marks.IsEmpty)
                return Resolve(text.AsSpan(first..end), _levels.AsSpan(first..end));
            Seq<int> cuts = first.Cons(marks.Map(static mark => mark.At).Add(end));
            Seq<(int At, int Length, int Offset)> pieces = cuts.Zip(cuts.Tail, static (at, stop) => (At: at, Length: stop - at))
                .Map((slice, index) => (slice.At, slice.Length, slice.At - first + index)).Strict();
            char[] marked = new char[end - first + marks.Count];
            foreach ((int at, int length, int offset) in pieces)
                text.AsSpan(at, length).CopyTo(marked.AsSpan(offset));
            foreach ((int index, (int at, char mark)) in marks.AsEnumerable().Index())
                marked[at - first + index] = mark;
            byte[] levels = new byte[marked.Length];
            byte level = Resolve(marked, levels);
            foreach ((int at, int length, int offset) in pieces)
                levels.AsSpan(offset, length).CopyTo(_levels.AsSpan(at));
            return level;
        }

        byte Resolve(ReadOnlySpan<char> content, Span<byte> destination)
            => (byte)UnicodeBidi.ResolveLevels(content, direction switch {
                TextDirection.LeftToRight => UnicodeBidiDirection.LeftToRight,
                TextDirection.RightToLeft => UnicodeBidiDirection.RightToLeft,
                TextDirection.Auto when rtl => FirstStrong(content),
                TextDirection.Auto => UnicodeBidiDirection.Auto,
            }, destination);
    }

    private Bidi(Bidi whole, int start, byte[] levels) => (_text, _ends, _bases, _start, _levels) = (whole._text, whole._ends, whole._bases, start, levels);

    internal static bool Separator(string text, int index)
        => Rune.TryGetRuneAt(text, index, out Rune rune) && UnicodeProperties.GetBidiClass(rune.Value) is UnicodeBidirectionalCategory.ParagraphSeparator;

    private static UnicodeBidiDirection FirstStrong(ReadOnlySpan<char> content) {
        int depth = 0;
        foreach (Rune rune in content.EnumerateRunes()) {
            UnicodeBidirectionalCategory category = UnicodeProperties.GetBidiClass(rune.Value);
            if (depth is 0 && category is UnicodeBidirectionalCategory.LeftToRight or UnicodeBidirectionalCategory.RightToLeft or UnicodeBidirectionalCategory.RightToLeftArabic)
                return category is UnicodeBidirectionalCategory.LeftToRight ? UnicodeBidiDirection.LeftToRight : UnicodeBidiDirection.RightToLeft;
            depth = category switch {
                UnicodeBidirectionalCategory.LeftToRightIsolate or UnicodeBidirectionalCategory.RightToLeftIsolate or UnicodeBidirectionalCategory.FirstStrongIsolate => depth + 1,
                UnicodeBidirectionalCategory.PopDirectionalIsolate when depth > 0 => depth - 1,
                _ => depth,
            };
        }

        return UnicodeBidiDirection.RightToLeft;
    }

    // --- [LEVELS]

    public static TextDirection Direction(byte level) => (level & 1) is 1 ? TextDirection.RightToLeft : TextDirection.LeftToRight;

    public TextDirection ParagraphDirection(int offset) => Direction(ParagraphLevel(offset));
    public byte LevelAt(int offset) => LeftToRight ? (byte)0 : _levels[offset - _start];

    public Bidi Line(int start, int end) {
        if (LeftToRight)
            return this;
        byte[] levels = _levels[(start - _start)..(end - _start)];
        UnicodeBidi.ResetLineLevels(_text.AsSpan(start..end), ParagraphLevel(start), levels);
        return new(this, start, levels);
    }

    public Seq<(int Start, int End, byte Level)> Runs(int start, int end) {
        if (LeftToRight)
            return start < end ? [(start, end, 0)] : [];
        List<(int Start, int End, byte Level)> runs = [];
        ReadOnlySpan<byte> levels = _levels.AsSpan((start - _start)..(end - _start));
        while (!levels.IsEmpty) {
            int count = levels.IndexOfAnyExcept(levels[0]) switch { < 0 => levels.Length, var next => next };
            runs.Add((start, start + count, levels[0]));
            start += count;
            levels = levels[count..];
        }

        return toSeq(runs);
    }

    private byte ParagraphLevel(int offset)
        => _bases[int.Min(_ends.AsSpan().BinarySearch(offset + 1) switch { < 0 and var next => ~next, var exact => exact }, _bases.Length - 1)];
}
