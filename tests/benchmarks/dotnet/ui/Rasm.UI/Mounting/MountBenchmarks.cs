using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.UI.Accessibility;
using Rasm.UI.Hosting;
using Rasm.UI.Mounting;
using SkiaSharp;

namespace Rasm.UI.Benchmarks.Mounting;

// --- [TYPES] ---------------------------------------------------------------------------

public enum QueueChange {
    Open = 0,
    OneRow = 1,
    Batch = 2,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory(nameof(Mounting))]
public class MountBenchmarks : IDisposable {
    private MountedPanel? _panel;
    private Mount? _start;
    private Seq<PaneContent> _contents;
    private ulong _expected;

    [Params(40, 400)]
    public int Rows { get; init; }

    [ParamsAllValues]
    public QueueChange Change { get; init; }

    [GlobalSetup]
    public void Prepare() {
        try {
            MountedPanel panel = MountedPanel.Open(TextScript.MixedBidi, MountedPanel.Viewport);
            _panel = panel;
            ImmutableArray<View> rows = MountedPanel.RenderQueue(Rows, TextScript.MixedBidi);
            Seq<PaneContent> original = MountedPanel.Queue(rows);
            int revised = Change switch {
                QueueChange.Open => 0,
                QueueChange.OneRow => 1,
                QueueChange.Batch => Rows / 4,
            };
            (_start, _contents) = Change is QueueChange.Open
                ? (panel.Mount, original)
                : (panel.Mount.Show(original, NodaTime.Duration.Zero).ThrowIfFail().Next,
                    MountedPanel.Queue([.. MountedPanel.RenderQueue(revised, TextScript.MixedBidi, revision: 1u), .. rows.Skip(revised)]));
            (Mount next, Output output) = ReconcileQueue().ThrowIfFail();
            Seq<SKRect> damage = toSeq(output.Changes.OfType<PaneChange.Painted>()).Bind(static paint => paint.Damage).Strict();
            Option<SKRect> affected = damage.Head.Map(first => damage.Tail.Fold(first, SKRect.Union));
            bool painted = output.Changes.OfType<PaneChange.Painted>().Any();
            bool intact = Change switch {
                QueueChange.Open => damage.IsEmpty && next.Spoken[MountedPanel.Pane].Flattened.Count(static node => node.Role == AccessRole.Radio) == Rows,
                QueueChange.OneRow => affected.Exists(static union => !union.IsEmpty && union.Height < MountedPanel.Viewport.Height / 4f)
                    && MountedPanel.Row(next, 0u).Spoken.Label != MountedPanel.Row(_start, 0u).Spoken.Label
                    && MountedPanel.Row(next, (uint)(Rows - 1)).Spoken.Label == MountedPanel.Row(_start, (uint)(Rows - 1)).Spoken.Label,
                QueueChange.Batch => affected.Exists(static union => !union.IsEmpty)
                    && MountedPanel.Row(next, 0u).Spoken.Label != MountedPanel.Row(_start, 0u).Spoken.Label
                    && MountedPanel.Row(next, (uint)(Rows - 1)).Spoken.Label == MountedPanel.Row(_start, (uint)(Rows - 1)).Spoken.Label,
            };
            DigestValidator.Require(nameof(ReconcileQueue), next.Panes.Count == 1 && painted && intact);
            _expected = MountedPanel.LayoutDigest((next, output));
        } catch {
            Dispose();
            throw;
        }
    }

    [Benchmark]
    public Fin<(Mount Next, Output Output)> ReconcileQueue() => DigestValidator.Required(_start).Show(_contents, NodaTime.Duration.Zero);

    [GlobalCleanup]
    public void Verify() {
        try {
            DigestValidator.RequireEqual(nameof(ReconcileQueue), _expected, MountedPanel.LayoutDigest(ReconcileQueue().ThrowIfFail()));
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
