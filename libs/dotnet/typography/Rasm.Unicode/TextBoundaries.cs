using System.Collections.Generic;
using System.ComponentModel;
using System.Globalization;
using System.Text;
using Meziantou.Framework;
using SuperLinq;

namespace Rasm.Unicode;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class TextBoundaries {
    [Description("Offsets a line can end at, between the words of Thai, Lao, Khmer and Burmese too. Japanese lets a line open with a small kana unless a strictness is given")]
    public static Seq<int> Lines(string text, CultureInfo culture, Option<UnicodeLineBreakStrictness> strictness = default,
        UnicodeWordBreakBehavior withinWords = UnicodeWordBreakBehavior.Normal) {
        List<int> stops = [0];
        foreach (UnicodeLineBreak stop in Meziantou.Framework.Unicode.EnumerateLineBreaks(text,
            text.Any(static letter => UnicodeProperties.GetLineBreakClass(letter) is UnicodeLineBreakClass.ComplexContext) ? IcuWordDictionary.CreateLineBreakDictionary() : null,
            strictness.IfNone(culture.TwoLetterISOLanguageName is "ja" ? UnicodeLineBreakStrictness.Normal : UnicodeLineBreakStrictness.Strict), withinWords))
            stops.Add(stop.Index);
        return toSeq(stops).Strict();
    }

    [Description("Offsets between words, spaces and marks, by dictionary in the scripts that write words without spaces")]
    public static Seq<int> Words(string text) {
        List<(int Start, int End, IcuDictionaryBreakEngine? Engine)> pieces = [];
        foreach (System.Range piece in Meziantou.Framework.Unicode.EnumerateWordBoundaries(text)) {
            (int start, int length) = piece.GetOffsetAndLength(text.Length);
            pieces.Add((start, start + length, Engine(text.AsSpan(start, length))));
        }

        return 0.Cons(toSeq(pieces.Segment(static (piece, before, _) => piece.Engine is null || piece.Engine != before.Engine))
            .Bind(run => run[0].Engine is { } engine ? Divided(engine, run[0].Start, run[^1].End) : [run[0].End])).Strict();

        Seq<int> Divided(IcuDictionaryBreakEngine engine, int start, int end) {
            int[] breaks = new int[end - start];
            int count = engine.FindBreaks(text.AsSpan(start..end), breaks);
            return toSeq(breaks).Take(count).Map(at => start + at).Add(end);
        }

        static IcuDictionaryBreakEngine? Engine(ReadOnlySpan<char> piece) {
            IcuDictionaryBreakEngine? engine = null;
            foreach (Rune letter in piece.EnumerateRunes()) {
                engine ??= IcuDictionaryBreakEngine.GetEngine(letter.Value);
                if (engine?.Handles(letter.Value) is not true)
                    return null;
            }

            return engine;
        }
    }

    [Description("Offsets between what a reader takes for one character")]
    public static Seq<int> Graphemes(ReadOnlySpan<char> text) {
        List<int> stops = [0];
        foreach (System.Range grapheme in Meziantou.Framework.Unicode.EnumerateGraphemeClusters(text))
            stops.Add(grapheme.End.GetOffset(text.Length));
        return toSeq(stops).Strict();
    }

    public static int Nearest(Seq<int> boundaries, int offset, bool after = false) {
        ReadOnlySpan<int> edges = boundaries.AsSpan();
        return edges.IsEmpty ? 0 : edges[int.Clamp(edges.BinarySearch(offset) switch { < 0 and var next => after ? ~next : ~next - 1, var exact => exact }, 0, edges.Length - 1)];
    }

    public static (int Start, int End) Around(Seq<int> boundaries, int offset)
        => (Nearest(boundaries, offset), Nearest(boundaries, offset + 1, after: true));

    public static (int Start, int End) ParagraphAt(string text, int offset) {
        int at = int.Clamp(offset, 0, text.Length);
        return (text.AsSpan(0, at).LastIndexOf('\n') + 1, text.IndexOf('\n', at) switch { < 0 => text.Length, var end => end });
    }
}
