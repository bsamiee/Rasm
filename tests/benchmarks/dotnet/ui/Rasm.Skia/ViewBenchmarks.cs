using System.Globalization;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.Editing;
using Rasm.Skia.Benchmarks.Sessions;
using Rasm.Skia.Layout;
using Rasm.Skia.Panels;
using Rasm.Skia.Sessions;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Benchmarks;

// --- [BENCHMARKS] ----------------------------------------------------------------------

[BenchmarkCategory(nameof(View))]
public class ViewBenchmarks : MountedPanel {
    private const int Spread = 4;

    private Mount? _start;
    private Seq<PaneContent> _contents;
    private ImmutableArray<string> _labels = [];

    [Params(40, 160, 640)]
    public int Rows { get; init; }

    private protected override TextScript Language => TextScript.Latin;

    private protected override Action Begin(Mount mount) {
        _labels = [.. Enumerable.Range(0, Rows).Select(index => Prose(words: 3, index))];
        Mount start = mount.Show(Inspector(revision: 0u), NodaTime.Duration.Zero).ThrowIfFail().Next;
        _start = start;
        _contents = Inspector(revision: 1u);
        return Observe(nameof(Drawn), Shown, (next, output) => Confined(output)
            && Matches(start, revision: 0u) && Matches(next, revision: 1u));

        bool Matches(Mount shown, uint revision)
            => shown.Laid.Trees.Values.ToSeq().Bind(static tree => tree.Layout.Preorder)
                .Choose(static node => node.TextNode).Map(static text => text.Written.Content)
                .Order(StringComparer.Ordinal).SequenceEqual(Texts(0, Rows, revision).Order(StringComparer.Ordinal), StringComparer.Ordinal);
    }

    [Benchmark]
    public int Drawn() => Shown().Next.Panes.Count;

    private (Mount Next, Dispatch Dispatch) Shown() => DigestValidator.Required(_start).Show(_contents, NodaTime.Duration.Zero).ThrowIfFail();

    // --- [CONTENT]

    private Seq<PaneContent> Inspector(uint revision)
        => [new PaneContent(Pane, new Place.Panel(), Tier.Panel, new View.Scroll(PhysicalAxis.Vertical, Section(0, Rows, revision))) { Width = Sizing.Fill }];

    private View Section(int first, int count, uint revision)
        => count <= Spread
            ? new View.Flex(PhysicalAxis.Vertical, toSeq(Enumerable.Range(first, count)).Map(View (index) => Field(index, revision)).Strict())
            : new View.Adaptive(_ => new View.Flex(PhysicalAxis.Vertical, [
                new View.Text(Heading(first, count)) { Role = TypeRole.Heading, MaxLines = 1 },
                .. Parts(first, count).Map(part => Section(part.First, part.Count, revision)),
            ])) { Key = new Key.Named(Heading(first, count)) };

    private View.Adaptive Field(int index, uint revision)
        => new(_ => new View.Flex(PhysicalAxis.Horizontal,
            new View.Text(_labels[index]) { MaxLines = 1, Width = Sizing.Fill },
            new View.Text(Value(index, revision)) { Style = StyleRole.Caption, MaxLines = 1 })) { Key = new Key.Ordinal((uint)index) };

    private static Seq<(int First, int Count)> Parts(int first, int count)
        => toSeq(Enumerable.Range(0, Spread)).Map(part => (First: first + (int)((long)count * part / Spread), End: first + (int)((long)count * (part + 1) / Spread)))
            .Map(static part => (part.First, Count: part.End - part.First)).Filter(static part => part.Count > 0).Strict();

    private Seq<string> Texts(int first, int count, uint revision)
        => count <= Spread
            ? toSeq(Enumerable.Range(first, count)).Bind(index => Seq(_labels[index], Value(index, revision)))
            : Heading(first, count).Cons(Parts(first, count).Bind(part => Texts(part.First, part.Count, revision)));

    private static string Heading(int first, int count) => string.Create(CultureInfo.InvariantCulture, $"Rows {first} to {first + count - 1}");
    private static string Value(int index, uint revision) => $"{((uint)index * 17u + (index is 0 ? revision : 0u)) % 100u}%";
}
