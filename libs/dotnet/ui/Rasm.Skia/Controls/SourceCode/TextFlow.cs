using System.Globalization;
using BitFaster.Caching.Lru;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Parts;
using Rasm.Skia.Typography;

namespace Rasm.Skia.Controls.SourceCode;

// --- [MODELS] --------------------------------------------------------------------------

public sealed class TextFlow {

    // --- [STATE]

    private static readonly FastConcurrentLru<Seq<string>, TextFlow> s_flows = new(capacity: 32);

    private readonly int[] _starts;

    private TextFlow(Seq<string> parts) {
        Parts = parts;
        Content = string.Join('\n', parts.AsEnumerable());
        _starts = [.. parts.Offsets(0, static (at, part) => at + part.Length + 1, static (_, at) => at)];
    }

    public static TextFlow Of(Seq<string> parts) => s_flows.GetOrAdd(parts, static held => new(held));

    public Seq<string> Parts { get; }
    public string Content { get; }

    // --- [NAVIGATION]

    public Option<int> PartAt(int offset)
        => Parts.IsEmpty ? None : Some(_starts.AsSpan().BinarySearch(offset) switch { < 0 and var next => int.Max(0, ~next - 1), var exact => exact });

    public Seq<System.Range> Matches(Search find, CultureInfo culture)
        => toSeq(Range(0, Parts.Count)).Bind(part => Located(find, part, culture)).Strict();

    public Option<TextSelection> Next(Search find, TextSelection from, CultureInfo culture, bool backward = false) {
        (int start, int end) = from.Range;
        int count = Parts.Count;
        return PartAt(backward ? start : end).Bind(first => toSeq(Range(0, count + 1)).Choose(step => {
            Seq<System.Range> hits = Located(find, (int)(((long)first + (backward ? count - step : step)) % count), culture);
            return (backward ? hits.Rev() : hits).Find(hit => step > 0 || (backward ? hit.End.Value <= start : hit.Start.Value >= end));
        }).Head).Map(hit => new TextSelection(Content, hit.Start.Value, hit.End.Value) { Affinity = CaretAffinity.Trailing });
    }

    private Seq<System.Range> Located(Search find, int part, CultureInfo culture) {
        int start = _starts[part];
        return find.Ranges(Parts[part], culture).Map(hit => (start + hit.Start.Value)..(start + hit.End.Value));
    }

    // --- [DRAWING]

    internal View.Text Selectable(View.Text text, int part, Bound<TextSelection> selection)
        => string.Equals(text.Content, Parts[part], StringComparison.Ordinal) ? text with {
            Behavior = text.Behavior with {
                Part = new Part.Select(selection with {
                    Value = selection.Value.Filter(held => string.Equals(held.Text, Content, StringComparison.Ordinal)) || Some(new TextSelection(Content, 0, 0)),
                }) { Start = _starts[part] },
            },
        } : text;
}
