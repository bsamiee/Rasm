using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.UI.Input;
using SkiaSharp;

namespace Rasm.UI.Benchmarks.Input;

// --- [TYPES] ---------------------------------------------------------------------------

public enum InputEventRegime {
    Hover = 0,
    Press = 1,
    Key = 2,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Input")]
public class InputEventBenchmarks {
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
        };
        _expected = MountFixtures.Digest(nameof(Receive), Receive());
    }

    [Benchmark]
    public Mount Receive() => ProceduralFixtures.Required(_mount).Receive(ProceduralFixtures.Required(_input), NodaTime.Duration.Zero);

    [GlobalCleanup]
    public void Verify() => DigestValidator.RequireEqual(nameof(Receive), _expected, MountFixtures.Digest(nameof(Receive), Receive()));
}
