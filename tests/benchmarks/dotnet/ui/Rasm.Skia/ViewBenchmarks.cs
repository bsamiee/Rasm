using System.Globalization;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Skia.Benchmarks.Mounting;
using Rasm.Skia.Hosting;
using Rasm.Skia.Layout;
using Rasm.Skia.Mounting;
using Rasm.Skia.Panels;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Skia.Benchmarks;

// --- [BENCHMARKS] ----------------------------------------------------------------------

[BenchmarkCategory(nameof(View))]
public class ViewBenchmarks : IDisposable {
    private const int Spread = 4;

    private MountedPanel? _panel;
    private Mount? _start;
    private Seq<PaneContent> _contents;
    private ulong _expected;

    [Params(40, 160, 640)]
    public int Rows { get; init; }

    [GlobalSetup]
    public void Prepare() {
        try {
            MountedPanel panel = MountedPanel.Open(TextScript.Latin, MountedPanel.Viewport);
            _panel = panel;
            Mount start = panel.Mount.Show(Inspector(Rows, revision: 0u), NodaTime.Duration.Zero).ThrowIfFail().Next;
            _start = start;
            _contents = Inspector(Rows, revision: 1u);
            (Mount next, Dispatch output) = Drawn().ThrowIfFail();
            Seq<SKRect> damage = toSeq(output.Changes.OfType<PaneChange.Painted>()).Bind(static paint => paint.Damage).Strict();
            bool confined = damage.Head.Map(first => damage.Tail.Fold(first, SKRect.Union))
                .Exists(static union => !union.IsEmpty && union.Height < MountedPanel.Viewport.Height / 4f);
            DigestValidator.Require(nameof(Drawn), confined
                && Written(start).Order(StringComparer.Ordinal).SequenceEqual(Texts(0, Rows, revision: 0u).Order(StringComparer.Ordinal), StringComparer.Ordinal)
                && Written(next).Order(StringComparer.Ordinal).SequenceEqual(Texts(0, Rows, revision: 1u).Order(StringComparer.Ordinal), StringComparer.Ordinal));
            _expected = MountedPanel.LayoutDigest((next, output));
        } catch {
            Dispose();
            throw;
        }
    }

    [Benchmark]
    public Fin<(Mount Next, Dispatch Dispatch)> Drawn() => DigestValidator.Required(_start).Show(_contents, NodaTime.Duration.Zero);

    [GlobalCleanup]
    public void Verify() {
        try {
            DigestValidator.RequireEqual(nameof(Drawn), _expected, MountedPanel.LayoutDigest(Drawn().ThrowIfFail()));
        } finally {
            Dispose();
        }
    }

    // --- [CONTENT]

    private static Seq<PaneContent> Inspector(int rows, uint revision)
        => [new PaneContent(MountedPanel.Pane, new Place.Panel(), Tier.Panel, new View.Scroll(PhysicalAxis.Vertical, Section(0, rows, revision))) { Width = Sizing.Fill }];

    private static View Section(int first, int count, uint revision)
        => count <= Spread
            ? new View.Flex(PhysicalAxis.Vertical, toSeq(Enumerable.Range(first, count)).Map(View (index) => Field(index, revision)).Strict())
            : new View.Adaptive(_ => new View.Flex(PhysicalAxis.Vertical, [
                new View.Text(Heading(first, count)) { Role = TypeRole.Heading, MaxLines = 1 },
                .. Parts(first, count).Map(part => Section(part.First, part.Count, revision)),
            ])) { Key = new Key.Named(Heading(first, count)) };

    private static View.Adaptive Field(int index, uint revision)
        => new(_ => new View.Flex(PhysicalAxis.Horizontal,
            new View.Text(Label(index)) { MaxLines = 1, BoxSizing = BoxSizing.Content with { Width = Sizing.Fill } },
            new View.Text(Value(index, revision)) { Style = StyleRole.Caption, MaxLines = 1 })) { Key = new Key.Ordinal((uint)index) };

    private static Seq<(int First, int Count)> Parts(int first, int count)
        => toSeq(Enumerable.Range(0, Spread)).Map(part => (First: first + (int)((long)count * part / Spread), End: first + (int)((long)count * (part + 1) / Spread)))
            .Map(static part => (part.First, Count: part.End - part.First)).Filter(static part => part.Count > 0).Strict();

    private static Seq<string> Texts(int first, int count, uint revision)
        => count <= Spread
            ? toSeq(Enumerable.Range(first, count)).Bind(index => Seq(Label(index), Value(index, revision)))
            : Heading(first, count).Cons(Parts(first, count).Bind(part => Texts(part.First, part.Count, revision)));

    private static string Heading(int first, int count) => string.Create(CultureInfo.InvariantCulture, $"Rows {first} to {first + count - 1}");

    private static string Label(int index) => MountedPanel.Prose(TextScript.Latin, words: 3, DeterministicLcg.DefaultSeed + (uint)index * 17u);

    private static string Value(int index, uint revision) => $"{((uint)index * 17u + (index is 0 ? revision : 0u)) % 100u}%";

    // --- [OBSERVATION]

    private static Seq<string> Written(Mount mount)
        => mount.Laid.Trees.Values.ToSeq().Bind(static tree => tree.Layout.Preorder).Choose(static node => node.TextNode).Map(static text => text.Written.Content).Strict();

    // --- [CLEANUP]

    public void Dispose() {
        Dispose(disposing: true);
        GC.SuppressFinalize(this);
    }

    protected virtual void Dispose(bool disposing) {
        using MountedPanel? panel = disposing ? Interlocked.Exchange(ref _panel, value: null) : null;
    }
}
