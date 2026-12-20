using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.Presentation.Hosting;
using Rasm.Presentation.Mounting;
using SkiaSharp;

namespace Rasm.Presentation.Benchmarks.Mounting;

// --- [OPERATIONS] ----------------------------------------------------------------------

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
            (Mount next, Dispatch output) = Show().ThrowIfFail();
            Seq<SKRect> damage = toSeq(output.Changes.OfType<PaneChange.Painted>()).Bind(static paint => paint.Damage).Strict();
            Option<SKRect> affected = damage.Head.Map(first => damage.Tail.Fold(first, SKRect.Union));
            bool painted = output.Changes.OfType<PaneChange.Painted>().Any();
            bool intact = affected.Exists(static union => !union.IsEmpty && union.Height < MountedPanel.Viewport.Height / 4f)
                && MountedPanel.Row(next, 0u).Spoken.Label != MountedPanel.Row(start, 0u).Spoken.Label
                && MountedPanel.Row(next, (uint)(Rows - 1)).Spoken.Label == MountedPanel.Row(start, (uint)(Rows - 1)).Spoken.Label;
            DigestValidator.Require(nameof(Show), next.Panes.Count is 1 && painted && intact);
            _expected = MountedPanel.LayoutDigest((next, output));
        } catch {
            Dispose();
            throw;
        }
    }

    [Benchmark]
    public Fin<(Mount Next, Dispatch Dispatch)> Show() => DigestValidator.Required(_start).Show(_contents, NodaTime.Duration.Zero);

    [GlobalCleanup]
    public void Verify() {
        try {
            DigestValidator.RequireEqual(nameof(Show), _expected, MountedPanel.LayoutDigest(Show().ThrowIfFail()));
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
