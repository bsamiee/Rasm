using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.Skia.Sessions;
using SkiaSharp;

namespace Rasm.Skia.Benchmarks.Sessions;

// --- [BENCHMARKS] ----------------------------------------------------------------------

[BenchmarkCategory(nameof(Mounting))]
public class MountBenchmarks : IDisposable {
    private MountedPanel? _panel;
    private Mount? _start;
    private Seq<PaneContent> _contents;
    private ulong _expected;

    [Params(40, 160, 640)]
    public int Rows { get; init; }

    [GlobalSetup]
    public void Prepare() {
        try {
            MountedPanel panel = MountedPanel.Open(TextScript.MixedBidi, MountedPanel.Viewport);
            _panel = panel;
            ImmutableArray<View> rows = MountedPanel.RenderQueue(Rows, TextScript.MixedBidi);
            Mount start = panel.Mount.Show(MountedPanel.Queue(rows), NodaTime.Duration.Zero).ThrowIfFail().Next;
            _start = start;
            _contents = MountedPanel.Queue([.. MountedPanel.RenderQueue(1, TextScript.MixedBidi, revision: 1u), .. rows.Skip(1)]);
            (Mount next, Dispatch output) = Shown();
            Seq<SKRect> damage = toSeq(output.Damaged.Values).Bind(static damage => damage.Areas).Strict();
            Option<SKRect> affected = damage.Head.Map(first => damage.Tail.Fold(first, SKRect.Union));
            bool intact = affected.Exists(static union => !union.IsEmpty && union.Height < MountedPanel.Viewport.Height / 4f)
                && MountedPanel.Row(next, 0u).Properties.Label != MountedPanel.Row(start, 0u).Properties.Label
                && MountedPanel.Row(next, (uint)(Rows - 1)).Properties.Label == MountedPanel.Row(start, (uint)(Rows - 1)).Properties.Label;
            DigestValidator.Require(nameof(Show), next.Panes.Count is 1 && intact);
            _expected = MountedPanel.LayoutDigest((next, output));
        } catch {
            Dispose();
            throw;
        }
    }

    [Benchmark]
    public int Show() => Shown().Next.Panes.Count;

    private (Mount Next, Dispatch Dispatch) Shown() => DigestValidator.Required(_start).Show(_contents, NodaTime.Duration.Zero).ThrowIfFail();

    [GlobalCleanup]
    public void Verify() {
        try {
            DigestValidator.RequireEqual(nameof(Show), _expected, MountedPanel.LayoutDigest(Shown()));
        } finally {
            Dispose();
        }
    }

    public void Dispose() {
        Dispose(disposing: true);
        GC.SuppressFinalize(this);
    }

    protected virtual void Dispose(bool disposing) {
        using MountedPanel? panel = disposing ? Interlocked.Exchange(ref _panel, value: null) : null;
    }
}
