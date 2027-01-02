using System.Collections.Generic;
using System.Globalization;
using System.Text;
using Meziantou.Framework;
using SuperLinq;

namespace Rasm.Unicode;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class TextBoundaries {
    public static Seq<int> Lines(string text, CultureInfo culture, Option<UnicodeLineBreakStrictness> strictness = default,
        UnicodeWordBreakBehavior withinWords = UnicodeWordBreakBehavior.Normal) {
        List<int> stops = [0];
        foreach (UnicodeLineBreak stop in Meziantou.Framework.Unicode.EnumerateLineBreaks(text,
            text.EnumerateRunes().Any(static rune => UnicodeProperties.GetLineBreakClass(rune.Value) is UnicodeLineBreakClass.ComplexContext) ? IcuWordDictionary.CreateLineBreakDictionary() : null,
            strictness.IfNone(culture.TwoLetterISOLanguageName is "ja" ? UnicodeLineBreakStrictness.Normal : UnicodeLineBreakStrictness.Strict), withinWords))
            stops.Add(stop.Index);
        return toSeq(stops);
    }

    public static Seq<int> Words(string text) {
        List<int> stops = [0];
        foreach (System.Range word in Meziantou.Framework.Unicode.EnumerateWordBoundaries(text))
            stops.Add(word.End.Value);
        if (Ascii.IsValid(text))
            return toSeq(stops);
        Seq<int> edges = Graphemes(text);
        return 0.Cons(toSeq(edges.Zip(edges.Tail, (first, last) => (Start: first, End: last, Engine: Engine(text.AsSpan(first..last))))
            .AsEnumerable().Segment((piece, before, _) => piece.Engine != before.Engine || (piece.Engine is null && stops.BinarySearch(piece.Start) >= 0)))
            .Bind(run => run[0].Engine is { } engine ? Divided(engine, run[0].Start, run[^1].End) : [run[^1].End])).Strict();

        Seq<int> Divided(IcuDictionaryBreakEngine engine, int start, int end) {
            int[] breaks = new int[end - start];
            int count = engine.FindBreaks(text.AsSpan(start..end), breaks);
            return toSeq(breaks).Take(count).Map(at => start + at).Filter(at => edges.AsSpan().BinarySearch(at) >= 0).Add(end);
        }

        static IcuDictionaryBreakEngine? Engine(ReadOnlySpan<char> piece) {
            IcuDictionaryBreakEngine? engine = null;
            foreach (Rune rune in piece.EnumerateRunes()) {
                engine ??= IcuDictionaryBreakEngine.GetEngine(rune.Value);
                if (engine?.Handles(rune.Value) is not true)
                    return null;
            }

            return engine;
        }
    }

    public static int Next(ReadOnlySpan<char> text) => Meziantou.Framework.Unicode.GetGraphemeClusterLength(text);

    public static Seq<int> Graphemes(ReadOnlySpan<char> text) {
        List<int> stops = [0];
        foreach (System.Range grapheme in Meziantou.Framework.Unicode.EnumerateGraphemeClusters(text))
            stops.Add(grapheme.End.GetOffset(text.Length));
        return toSeq(stops);
    }

    public static int Nearest(Seq<int> boundaries, int offset, bool after = false) {
        ReadOnlySpan<int> edges = boundaries.AsSpan();
        return edges.IsEmpty ? 0 : edges[int.Clamp(edges.BinarySearch(offset) switch { < 0 and var next => after ? ~next : ~next - 1, var exact => exact }, 0, edges.Length - 1)];
    }

    public static (int Start, int End) Around(Seq<int> boundaries, int offset)
        => (Nearest(boundaries, offset), Nearest(boundaries, int.Min(offset, int.MaxValue - 1) + 1, after: true));

    public static System.Range Covering(Seq<int> boundaries, System.Range range) {
        int length = boundaries.Last.IfNone(0);
        return Nearest(boundaries, range.Start.GetOffset(length))..Nearest(boundaries, range.End.GetOffset(length), after: true);
    }

    public static bool IsHardBreak(string text, int index)
        => Rune.TryGetRuneAt(text, index, out Rune rune) && UnicodeProperties.GetLineBreakClass(rune.Value) is UnicodeLineBreakClass.MandatoryBreak
            or UnicodeLineBreakClass.CarriageReturn or UnicodeLineBreakClass.LineFeed or UnicodeLineBreakClass.NextLine;

    public static Seq<int> HardStops(string text) => Ends(text, IsHardBreak);

    internal static Seq<int> Ends(string text, Func<string, int, bool> separates)
        => [.. Enumerable.Range(1, int.Max(0, text.Length - 1)).Where(end => separates(text, end - 1) && (text[end - 1] is not '\r' || text[end] is not '\n')), text.Length];

    public static (int Start, int End) ParagraphAt(string text, int offset) {
        int caret = int.Clamp(offset, 0, text.Length);
        int at = caret > 0 && text.AsSpan(caret - 1).StartsWith("\r\n", StringComparison.Ordinal) ? caret - 1 : caret;
        return (Enumerable.Range(0, at).LastOrDefault(index => IsHardBreak(text, index), -1) + 1,
            Enumerable.Range(at, text.Length - at).FirstOrDefault(index => IsHardBreak(text, index), text.Length));
    }
}
