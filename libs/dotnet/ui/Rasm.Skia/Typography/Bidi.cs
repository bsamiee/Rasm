using System.Collections.Generic;
using System.Globalization;
using System.Text;
using Meziantou.Framework;
using SuperLinq;
using Topten.RichTextKit;

namespace Rasm.Skia.Typography;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Bidi {

    // --- [MODELS]

    internal sealed class Result(string text, byte[] levels, (int End, byte Level)[] paragraphs, bool simpleLtr) {
        private readonly int[] _ends = System.Array.ConvertAll(paragraphs, static paragraph => paragraph.End);
        internal ReadOnlyMemory<byte> Levels => levels;
        internal bool IsSimpleLtr => simpleLtr;
        internal byte BaseLevel => paragraphs[0].Level;
        internal TextDirection BaseDirection => Direction(BaseLevel);

        internal byte LevelAt(int offset) => paragraphs[int.Min(Paragraph.Past(_ends, offset), paragraphs.Length - 1)].Level;

        internal byte[] LineLevels(int start, int end) {
            byte[] line = levels[start..end];
            UnicodeBidi.ResetLineLevels(text.AsSpan(start, end - start), LevelAt(start), line);
            return line;
        }
    }

    // --- [RESOLUTION]

    internal static Result Resolve(string text, TextDirection requested, CultureInfo culture, Seq<(int Start, int Length, TextStyle Style)> styles = default) {
        if (text.Length is 0) {
            byte emptyLevel = requested is TextDirection.RTL || (requested is TextDirection.Auto && culture.TextInfo.IsRightToLeft) ? (byte)1 : (byte)0;
            return new Result(text, [], [(0, emptyLevel)], emptyLevel is 0);
        }

        byte[] levels = new byte[text.Length];
        Seq<(int Start, int End, TextDirection Direction)> overrides = toSeq(styles
            .Filter(run => run.Style.TextDirection is not TextDirection.Auto && run.Style.TextDirection != requested).AsEnumerable()
            .Segment(static (run, before, _) => run.Start != before.Start + before.Length || run.Style.TextDirection != before.Style.TextDirection || run.Style.Part != before.Style.Part)
            .Select(static joined => (joined[0].Start, joined[^1].Start + joined[^1].Length, joined[0].Style.TextDirection))).Strict();
        List<(int End, byte Level)> paragraphs = [];
        bool simpleLtr = true;
        int start = 0;
        for (int end = 1; end <= text.Length; end++) {
            if (end != text.Length && (!IsParagraphSeparator(text[end - 1]) || (text[end - 1] is '\r' && text[end] is '\n')))
                continue;
            (byte level, bool simple) = ResolveParagraph(start, end);
            paragraphs.Add((end, level));
            (start, simpleLtr) = (end, simpleLtr && simple);
        }

        return new Result(text, levels, [.. paragraphs], simpleLtr);

        (byte Level, bool Simple) ResolveParagraph(int first, int end) {
            int contentEnd = end;
            while (contentEnd > first && IsParagraphSeparator(text[contentEnd - 1]))
                contentEnd--;
            Seq<(int First, int Last, TextDirection Direction)> isolated = (
                from row in overrides
                where row.Start < contentEnd && row.End > first
                select (int.Max(row.Start, first), int.Min(row.End, contentEnd), row.Direction)).Strict();
            if (!isolated.IsEmpty)
                return (Isolated(text, first, end, isolated, requested, culture, levels), false);
            ReadOnlySpan<char> span = text.AsSpan(first, end - first);
            UnicodeBidiDirection direction = Requested(span, requested, culture);
            return direction is not UnicodeBidiDirection.RightToLeft && !UnicodeBidi.MayRequireBidi(span)
                ? ((byte)0, true)
                : ((byte)UnicodeBidi.ResolveLevels(span, direction, levels.AsSpan(first, end - first)), false);
        }
    }

    private static bool IsParagraphSeparator(char value) => UnicodeProperties.GetBidiClass(value) is UnicodeBidirectionalCategory.ParagraphSeparator;

    private static byte Isolated(string text, int start, int end, Seq<(int First, int Last, TextDirection Direction)> isolated, TextDirection requested,
        CultureInfo culture, byte[] levels) {
        const char LeftToRightIsolate = '\u2066';
        const char RightToLeftIsolate = '\u2067';
        const char PopDirectionalIsolate = '\u2069';
        StringBuilder expanded = new();
        int cursor = start;
        foreach ((int first, int last, TextDirection direction) in isolated) {
            _ = expanded.Append(text, cursor, first - cursor).Append(direction is TextDirection.LTR ? LeftToRightIsolate : RightToLeftIsolate)
                .Append(text, first, last - first).Append(PopDirectionalIsolate);
            cursor = last;
        }

        string marked = expanded.Append(text, cursor, end - cursor).ToString();
        byte[] resolved = new byte[marked.Length];
        int level = UnicodeBidi.ResolveLevels(marked, Requested(marked, requested, culture), resolved);
        ReadOnlySpan<byte> rest = resolved;
        cursor = start;
        foreach ((int first, int last, _) in isolated) {
            rest[..(first - cursor)].CopyTo(levels.AsSpan(cursor));
            rest[(first - cursor + 1)..(last - cursor + 1)].CopyTo(levels.AsSpan(first));
            rest = rest[(last - cursor + 2)..];
            cursor = last;
        }

        rest.CopyTo(levels.AsSpan(cursor));
        return (byte)level;
    }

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

    internal static TextDirection Direction(byte level) => (level & 1) is 1 ? TextDirection.RTL : TextDirection.LTR;

    internal static Seq<T> VisualOrder<T>(Seq<T> logical, Func<T, byte> levelOf) {
        if (logical.Count <= 1)
            return logical;
        int[] visual = new int[logical.Count];
        UnicodeBidi.GetVisualOrder([.. logical.Map(levelOf)], visual);
        return toSeq(visual).Map(index => logical[index]).Strict();
    }

    private static UnicodeBidiDirection Requested(ReadOnlySpan<char> text, TextDirection requested, CultureInfo culture)
        => requested switch {
            TextDirection.LTR => UnicodeBidiDirection.LeftToRight,
            TextDirection.RTL => UnicodeBidiDirection.RightToLeft,
            TextDirection.Auto => culture.TextInfo.IsRightToLeft && !HasStrong(text)
                ? UnicodeBidiDirection.RightToLeft
                : UnicodeBidiDirection.Auto,
        };

    private static bool HasStrong(ReadOnlySpan<char> text) {
        int depth = 0;
        foreach (Rune rune in text.EnumerateRunes()) {
            UnicodeBidirectionalCategory category = UnicodeProperties.GetBidiClass(rune.Value);
            if (category is UnicodeBidirectionalCategory.LeftToRightIsolate or UnicodeBidirectionalCategory.RightToLeftIsolate or UnicodeBidirectionalCategory.FirstStrongIsolate)
                depth++;
            else if (category is UnicodeBidirectionalCategory.PopDirectionalIsolate)
                depth = int.Max(0, depth - 1);
            else if (depth is 0 && category is UnicodeBidirectionalCategory.LeftToRight or UnicodeBidirectionalCategory.RightToLeft or UnicodeBidirectionalCategory.RightToLeftArabic)
                return true;
        }

        return false;
    }
}
