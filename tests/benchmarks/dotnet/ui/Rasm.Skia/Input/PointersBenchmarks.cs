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
public class PointersBenchmarks : MountedPanel {
    private const float ScrollStep = 36f;

    private Mount? _mount;
    private InputEvent? _input;

    [Params(40, 160, 640)]
    public int Rows { get; init; }

    [ParamsAllValues]
    public PointerMotion Motion { get; init; }

    private protected override Action Begin(Mount mount) {
        (_mount, SKRect row) = Target(mount, Rows);
        SKPoint at = new(row.MidX, row.MidY);
        _input = Motion switch {
            PointerMotion.Hover => new InputEvent.Hover(Some(at)),
            PointerMotion.Scroll => new InputEvent.Scroll(EditPhase.Step, at, new Vector2(0f, -ScrollStep)) { Precise = true },
        };
        return Observe(nameof(Route), Routed, (next, output) => Motion switch {
            PointerMotion.Hover => next.Hovered.Exists(static key => key is Key.Path { Segments: var path } && path.Last == Some<Key>(new Key.Ordinal(TargetRow))),
            PointerMotion.Scroll => output.Taken
                && next.Panes.Exists(static pane => pane.Painting.Scrollers.Values.Any(static scroller => MathF.Abs(scroller.Value - ScrollStep) < 1e-3f))
                && MathF.Abs(row.Top - QueueRow(next, TargetRow).Frame.Top - ScrollStep) < 1e-3f,
        });
    }

    [Benchmark]
    public bool Route() => Routed().Dispatch.Taken;

    private (Mount Next, Dispatch Dispatch) Routed() => DigestValidator.Required(_mount).Receive(Pane, DigestValidator.Required(_input), NodaTime.Duration.Zero);
}
