using System.Collections.Generic;
using System.Globalization;
using Meziantou.Framework;
using SuperLinq;
using Topten.RichTextKit;

namespace Rasm.Skia.Typography;

internal static class Bidi {
    internal sealed record Result(string Text, byte[] Levels, Seq<(int End, byte Level)> Paragraphs) {
        internal byte BaseLevel => Paragraphs.Head.Map(static paragraph => paragraph.Level).IfNone(0);
        internal TextDirection BaseDirection => Direction(BaseLevel);

        internal byte LevelAt(int offset)
            => Paragraphs.Find(paragraph => offset < paragraph.End).Map(static paragraph => paragraph.Level)
                .IfNone(() => Paragraphs.Last.Map(static paragraph => paragraph.Level).IfNone(BaseLevel));

        internal byte[] LineLevels(int start, int end) {
            byte[] line = Levels[start..end];
            UnicodeBidi.ResetLineLevels(Text.AsSpan(start, end - start), LevelAt(start), line);
            return line;
        }
    }

    internal static Result Resolve(string text, TextDirection requested, CultureInfo culture, Seq<(int Start, int Length, TextStyle Style)> styles = default) {
        byte[] levels = new byte[text.Length];
        Seq<int> ends = toSeq(text
            .Select((character, index) => (character, index))
            .Where(at => IsParagraphSeparator(at.character)
                && (at.character is not '\r' || at.index + 1 >= text.Length || text[at.index + 1] is not '\n'))
            .Select(static at => at.index + 1)
            .Append(text.Length).Distinct());
        Seq<(int End, byte Level)> paragraphs = toSeq(ends.Prepend(0).Zip(ends, (start, end) => (
            End: end,
            Level: ResolveParagraph(start, end)))).Strict();
        return new Result(text, levels, paragraphs);

        byte ResolveParagraph(int start, int end) {
            int contentEnd = end - Enumerable.Range(start, end - start).Reverse().TakeWhile(index => IsParagraphSeparator(text[index])).Count();
            Seq<(int First, int Last, TextDirection Direction)> isolated = (
                from row in styles
                where row.Style.TextDirection is not TextDirection.Auto && row.Style.TextDirection != requested
                    && row.Start < contentEnd && row.Start + row.Length > start
                select (int.Max(row.Start, start), int.Min(row.Start + row.Length, contentEnd), row.Style.TextDirection)).Strict();
            return isolated.IsEmpty
                ? (byte)UnicodeBidi.ResolveLevels(text.AsSpan(start, end - start), Requested(text, start, end, requested, culture), levels.AsSpan(start, end - start))
                : Isolated(text, start, end, isolated, requested, culture, levels);
        }
    }

    private static bool IsParagraphSeparator(char value) => UnicodeProperties.GetBidiClass(value) is UnicodeBidirectionalCategory.ParagraphSeparator;

    private static byte Isolated(string text, int start, int end, Seq<(int First, int Last, TextDirection Direction)> isolated, TextDirection requested,
        CultureInfo culture, byte[] levels) {
        const char PopDirectionalIsolate = '\u2069';
        Seq<(char Value, int Source)> encoded = toSeq(isolated.Prepend((First: start, Last: start, Direction: TextDirection.Auto)).Append((First: end, Last: end, Direction: TextDirection.Auto))
            .Window(2, pair => {
                (int first, int last, TextDirection direction) = pair[0];
                IEnumerable<(char Value, int Source)> rest = TextAt(last, pair[1].First);
                IEnumerable<(char Value, int Source)> isolatedText = direction switch {
                    TextDirection.Auto => [],
                    TextDirection.LTR or TextDirection.RTL => TextAt(first, last)
                        .Prepend((direction is TextDirection.LTR ? '\u2066' : '\u2067', -1)).Append((PopDirectionalIsolate, -1)),
                };
                return isolatedText.Concat(rest);
            }).SelectMany(identity)).Strict();
        char[] characters = [.. encoded.Map(static character => character.Value)];
        string expanded = new(characters);
        byte[] expandedLevels = new byte[expanded.Length];
        int level = UnicodeBidi.ResolveLevels(expanded, Requested(expanded, 0, expanded.Length, requested, culture), expandedLevels);
        toSeq(encoded.AsEnumerable().Index().Where(static row => row.Item.Source >= 0))
            .Iter(row => levels[row.Item.Source] = expandedLevels[row.Index]);
        return (byte)level;

        IEnumerable<(char Value, int Source)> TextAt(int first, int last)
            => Enumerable.Range(first, last - first).Select(index => (text[index], index));
    }

    internal static IEnumerable<(int Start, int End, byte Level)> Segments(int start, int end, byte[] levels, int offset = 0)
        => Enumerable.Range(start, end - start).GroupAdjacent(index => levels[index - offset],
            static (level, indices) => (indices[0], indices[^1] + 1, level));

    internal static TextDirection Direction(byte level) => (level & 1) is 1 ? TextDirection.RTL : TextDirection.LTR;

    internal static Seq<T> VisualOrder<T>(Seq<T> logical, Func<T, byte> levelOf) {
        return logical.Count <= 1 ? logical : Reordered();

        Seq<T> Reordered() {
            T[] items = [.. logical];
            int[] visual = new int[items.Length];
            UnicodeBidi.GetVisualOrder(System.Array.ConvertAll(items, item => levelOf(item)), visual);
            return toSeq(visual.Select(index => items[index]));
        }
    }

    private static UnicodeBidiDirection Requested(string text, int start, int end, TextDirection requested, CultureInfo culture)
        => requested switch {
            TextDirection.LTR => UnicodeBidiDirection.LeftToRight,
            TextDirection.RTL => UnicodeBidiDirection.RightToLeft,
            TextDirection.Auto => culture.TextInfo.IsRightToLeft && !HasStrong(text[start..end])
                ? UnicodeBidiDirection.RightToLeft
                : UnicodeBidiDirection.Auto,
        };

    private static bool HasStrong(string text)
        => SuperEnumerable.Scan(text.EnumerateRunes().Select(static rune => UnicodeProperties.GetBidiClass(rune.Value)),
            (Depth: 0, Strong: false), static (state, category) => (
                Depth: (category is UnicodeBidirectionalCategory.LeftToRightIsolate or UnicodeBidirectionalCategory.RightToLeftIsolate
                    or UnicodeBidirectionalCategory.FirstStrongIsolate) ? state.Depth + 1
                    : category is UnicodeBidirectionalCategory.PopDirectionalIsolate ? int.Max(0, state.Depth - 1) : state.Depth,
                Strong: state.Depth is 0 && category is UnicodeBidirectionalCategory.LeftToRight
                    or UnicodeBidirectionalCategory.RightToLeft or UnicodeBidirectionalCategory.RightToLeftArabic)).Any(static state => state.Strong);
}
