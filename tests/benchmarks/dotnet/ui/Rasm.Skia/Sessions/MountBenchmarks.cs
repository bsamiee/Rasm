using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.Skia.Sessions;

namespace Rasm.Skia.Benchmarks.Sessions;

// --- [BENCHMARKS] ----------------------------------------------------------------------

[BenchmarkCategory(nameof(Sessions))]
public class MountBenchmarks : MountedPanel {
    private Mount? _start;
    private Seq<PaneContent> _contents;

    [Params(40, 160, 640)]
    public int Rows { get; init; }

    private protected override Action Begin(Mount mount) {
        ImmutableArray<View> rows = RenderQueue(Rows);
        Mount start = mount.Show(Queue(rows), NodaTime.Duration.Zero).ThrowIfFail().Next;
        _start = start;
        _contents = Queue([.. RenderQueue(1, revision: 1), .. rows.Skip(1)]);
        return Observe(nameof(Show), Shown, (next, output) => next.Panes.Count is 1 && Confined(output)
            && QueueRow(next, 0u).Properties.Label != QueueRow(start, 0u).Properties.Label
            && QueueRow(next, (uint)(Rows - 1)).Properties.Label == QueueRow(start, (uint)(Rows - 1)).Properties.Label);
    }

    [Benchmark]
    public int Show() => Shown().Next.Panes.Count;

    private (Mount Next, Dispatch Dispatch) Shown() => DigestValidator.Required(_start).Show(_contents, NodaTime.Duration.Zero).ThrowIfFail();
}
