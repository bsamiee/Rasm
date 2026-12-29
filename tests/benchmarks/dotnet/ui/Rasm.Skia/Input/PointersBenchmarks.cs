using System.Numerics;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.Editing;
using Rasm.Skia.Benchmarks.Sessions;
using Rasm.Skia.Hosting;
using Rasm.Skia.Sessions;
using SkiaSharp;

namespace Rasm.Skia.Benchmarks.Input;

// --- [FIXTURES] ------------------------------------------------------------------------

public enum PointerMotion {
    Hover = 0,
    Scroll = 1,
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

[BenchmarkCategory(nameof(Sessions), nameof(Input))]
public class PointersBenchmarks : IDisposable {
    private const uint TargetRow = 6u;
    private const float ScrollStep = 36f;

    private MountedPanel? _panel;
    private Mount? _mount;
    private InputEvent? _input;
    private SKRect _row;
    private ulong _expected;

    [Params(40, 160, 640)]
    public int Rows { get; init; }

    [ParamsAllValues]
    public PointerMotion Motion { get; init; }

    [GlobalSetup]
    public void Prepare() {
        try {
            MountedPanel panel = MountedPanel.Open(TextScript.MixedBidi, MountedPanel.Viewport);
            _panel = panel;
            _mount = panel.Mount.Show(MountedPanel.Queue(MountedPanel.RenderQueue(Rows, TextScript.MixedBidi)), NodaTime.Duration.Zero).ThrowIfFail().Next;
            _row = MountedPanel.Row(_mount, TargetRow).Frame;
            SKPoint at = new(_row.MidX, _row.MidY);
            _input = Motion switch {
                PointerMotion.Hover => new InputEvent.Hover(Some(at)),
                PointerMotion.Scroll => new InputEvent.Scroll(EditPhase.Step, at, new Vector2(0f, -ScrollStep)) { Precise = true },
            };
            (Mount next, Dispatch output) = Routed();
            DigestValidator.Require(nameof(Route), Motion switch {
                PointerMotion.Hover => next.Hovered.Exists(static key => key is Key.Path { Segments: var path } && path.Last == Some<Key>(new Key.Ordinal(TargetRow))),
                PointerMotion.Scroll => output.Taken
                    && next.Panes.Exists(static pane => pane.Painting.Scrollers.Values.Any(static scroller => MathF.Abs(scroller.Value - ScrollStep) < 1e-3f))
                    && MathF.Abs(_row.Top - MountedPanel.Row(next, TargetRow).Frame.Top - ScrollStep) < 1e-3f,
            });
            _expected = MountedPanel.LayoutDigest((next, output));
        } catch {
            Dispose();
            throw;
        }
    }

    [Benchmark]
    public bool Route() => Routed().Dispatch.Taken;

    private (Mount Next, Dispatch Dispatch) Routed() => DigestValidator.Required(_mount).Receive(MountedPanel.Pane, DigestValidator.Required(_input), NodaTime.Duration.Zero);

    [GlobalCleanup]
    public void Verify() {
        try {
            DigestValidator.RequireEqual(nameof(Route), _expected, MountedPanel.LayoutDigest(Routed()));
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
