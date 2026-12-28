using System.Collections.Generic;
using System.Globalization;
using ICU4N.Text;
using Meziantou.Framework;
using Rasm.Traversals;

namespace Rasm.Typography;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class TextBoundaries {
    public static Seq<int> Lines(string text, CultureInfo culture) => Stops(BreakIterator.GetLineInstance(culture), text);

    public static Seq<int> Words(string text, CultureInfo culture) => Stops(BreakIterator.GetWordInstance(culture), text);

    private static Seq<int> Stops(BreakIterator iterator, string text) {
        List<int> stops = [];
        iterator.SetText(text);
        for (int boundary = iterator.First(); boundary != BreakIterator.Done; boundary = iterator.Next())
            stops.Add(boundary);
        return toSeq(stops).Strict();
    }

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

    public static (int Start, int End) ParagraphAt(string text, int offset) {
        int at = TextSelection.Clamp(text, offset);
        return (text.AsSpan(0, at).LastIndexOf('\n') + 1, text.IndexOf('\n', at) switch { < 0 => text.Length, var end => end });
    }
}
