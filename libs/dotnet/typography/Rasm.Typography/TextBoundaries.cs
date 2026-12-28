using System.Collections.Generic;
using System.Globalization;
using ICU4N.Text;
using Meziantou.Framework;
using Rasm.Traversals;

namespace Rasm.Typography;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class TextBoundaries {
    private sealed class Breaks(Func<CultureInfo, BreakIterator> open) {
        private readonly ThreadLocal<(CultureInfo Culture, BreakIterator Iterator)?> _held = new();

        internal Seq<int> Of(string text, CultureInfo culture) => text.Length is 0 ? [0] : Found(text, culture);

        private Seq<int> Found(string text, CultureInfo culture) {
            BreakIterator iterator = (_held.Value is { } held && held.Culture.Equals(culture) ? held : (_held.Value = (culture, open(culture))).Value).Iterator;
            iterator.SetText(text);
            try {
                List<int> stops = [];
                for (int boundary = iterator.First(); boundary != BreakIterator.Done; boundary = iterator.Next())
                    stops.Add(boundary);
                return toSeq(stops).Strict();
            } finally {
                iterator.SetText("");
            }
        }
    }

    private static readonly Breaks s_lines = new(BreakIterator.GetLineInstance);
    private static readonly Breaks s_words = new(BreakIterator.GetWordInstance);

    public static Seq<int> Lines(string text, CultureInfo culture) => s_lines.Of(text, culture);

    public static Seq<int> Words(string text, CultureInfo culture) => s_words.Of(text, culture);

    public static Seq<int> Graphemes(ReadOnlySpan<char> text) {
        List<int> breaks = [0];
        foreach (System.Range grapheme in Unicode.EnumerateGraphemeClusters(text))
            breaks.Add(grapheme.End.GetOffset(text.Length));
        return toSeq(breaks).Strict();
    }

    public static int Nearest(Seq<int> boundaries, int offset, bool after = false) {
        ReadOnlySpan<int> edges = boundaries.AsSpan();
        return edges.IsEmpty ? 0 : edges[int.Clamp(after ? edges.UpperBound(offset - 1) : edges.UpperBound(offset) - 1, 0, edges.Length - 1)];
    }

    public static (int Start, int End) Around(Seq<int> boundaries, int offset)
        => (Nearest(boundaries, offset), Nearest(boundaries, offset + 1, after: true));

    public static (int Start, int End) LineAt(string text, int offset) {
        int at = TextSelection.Clamp(text, offset);
        return (text.AsSpan(0, at).LastIndexOf('\n') + 1, text.IndexOf('\n', at) switch { < 0 => text.Length, var end => end });
    }
}
