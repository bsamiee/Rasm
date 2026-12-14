using System.Numerics;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.UI.Input;
using Rasm.UI.Styling;
using SkiaSharp;

namespace Rasm.UI.Benchmarks.Input;

// --- [TYPES] ---------------------------------------------------------------------------

public enum InputEventRegime {
    Hover = 0,
    Press = 1,
    Key = 2,
    Wheel = 3,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Input")]
public class InputEventBenchmarks {
    private const float Viewport = 480f;
    private Mount? _mount;
    private InputEvent? _input;
    private ulong _expected;

    [Params(40, 400)]
    public int Rows { get; init; }

    [ParamsAllValues]
    public InputEventRegime Regime { get; init; }

    [GlobalSetup]
    public void Prepare() {
        Mount mount = MountFixtures.Mounted(Rows, TextCorpus.MixedBidi);
        SKRect row = MountFixtures.Row(mount, (uint)(Rows - 2));
        SKPoint at = new(row.MidX, row.MidY);
        (_mount, _input) = Regime switch {
            InputEventRegime.Hover => (mount, new InputEvent.Hover(Some(at))),
            InputEventRegime.Press => (mount, new InputEvent.Pointer(Edit.Of(EditPhase.Begin, new PointerSample(at)), Clicks: 1)),
            InputEventRegime.Key => (mount.Receive(new InputEvent.Perform(Act.Next, new Target.Focused()), NodaTime.Duration.Zero), (InputEvent)new InputEvent.Perform(Act.Down, new Target.Focused())),
            InputEventRegime.Wheel => (
                Mount.Create(mount.Host with { Size = new SKSize(mount.Host.Size.Width, Viewport) }, StyleSheet.Base,
                    new View.Scroll(PhysicalAxis.Vertical, MountFixtures.List(Rows, TextCorpus.MixedBidi)), MountFixtures.Shaping).ThrowIfFail(),
                new InputEvent.Scroll(new SKPoint(at.X, Viewport / 2f), Edit.Of(EditPhase.Step, new Vector2(0f, 24f)))),
        };
        _expected = MountFixtures.Digest(nameof(Receive), Receive());
    }

    [Benchmark]
    public Mount Receive() => ProceduralFixtures.Required(_mount).Receive(ProceduralFixtures.Required(_input), NodaTime.Duration.Zero);

    [GlobalCleanup]
    public void Verify() => DigestValidator.RequireEqual(nameof(Receive), _expected, MountFixtures.Digest(nameof(Receive), Receive()));
}
