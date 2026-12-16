using System.Numerics;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.UI.Editing;
using Rasm.UI.Hosting;
using Rasm.UI.Input;
using Rasm.UI.Layout;
using Rasm.UI.Mounting;
using Rasm.UI.Styling;
using SkiaSharp;

namespace Rasm.UI.Benchmarks.Mounting;

// --- [TYPES] ---------------------------------------------------------------------------

public enum MeasuredRegime {
    SameCulture = 0,
    ChangedCulture = 1,
}

public enum InputEventRegime {
    Hover = 0,
    Press = 1,
    Key = 2,
    Wheel = 3,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Mounting")]
public class MountBenchmarks {
    private Stage? _stage;
    private SolvedTheme? _theme;
    private View? _view;
    private ulong _expected;

    [Params(40, 400)]
    public int Rows { get; init; }

    [ParamsAllValues]
    public TextCorpus Script { get; init; }

    [GlobalSetup]
    public void Prepare() {
        (_stage, _theme, _view) = (MountFixtures.Staged(Rows), MountFixtures.Solved(MountFixtures.Appearance(MountFixtures.Culture(Script))), MountFixtures.List(Rows, Script));
        _expected = MountFixtures.Digest(nameof(Show), Show());
    }

    [Benchmark]
    public (Mount Next, Output Output) Show()
        => MountFixtures.Mounted(ProceduralFixtures.Required(_stage), ProceduralFixtures.Required(_theme), ProceduralFixtures.Required(_view));

    [GlobalCleanup]
    public void Verify() => DigestValidator.RequireEqual(nameof(Show), _expected, MountFixtures.Digest(nameof(Show), Show()));
}

[BenchmarkCategory("Mounting")]
public class ViewBenchmarks {
    private const int Rows = 400;
    private Mount? _mount;
    private View? _view;
    private ulong _expected;

    [Params(1, 100)]
    public int Changed { get; init; }

    [GlobalSetup]
    public void Prepare() {
        (_mount, _view) = (MountFixtures.Mounted(Rows, TextCorpus.MixedBidi).Next, MountFixtures.List(Rows, TextCorpus.MixedBidi, Changed));
        _expected = MountFixtures.Digest(nameof(Show), Show());
    }

    [Benchmark]
    public (Mount Next, Output Output) Show()
        => ProceduralFixtures.Required(_mount).Show([MountFixtures.Content(ProceduralFixtures.Required(_view))], NodaTime.Duration.Zero).ThrowIfFail();

    [GlobalCleanup]
    public void Verify() => DigestValidator.RequireEqual(nameof(Show), _expected, MountFixtures.Digest(nameof(Show), Show()));
}

[BenchmarkCategory("Mounting")]
public class MeasuredBenchmarks {
    private const int Rows = 400;
    private Mount? _mount;
    private Stage? _stage;
    private SolvedTheme? _theme;
    private ulong _expected;

    [ParamsAllValues]
    public MeasuredRegime Regime { get; init; }

    [GlobalSetup]
    public void Prepare() {
        HostAppearance host = MountFixtures.Appearance(Regime switch {
            MeasuredRegime.SameCulture => MountFixtures.Persian,
            MeasuredRegime.ChangedCulture => MountFixtures.English,
        });
        (_mount, _stage) = (MountFixtures.Mounted(Rows, TextCorpus.MixedBidi).Next, MountFixtures.Staged(Rows));
        _theme = (Theme.Of(host) with { Rules = MountFixtures.Spacious }).Solved(host).ThrowIfFail();
        _expected = MountFixtures.Digest(nameof(Measured), Measured());
    }

    [Benchmark]
    public (Mount Next, Output Output) Measured()
        => ProceduralFixtures.Required(_mount).Measured(ProceduralFixtures.Required(_stage), ProceduralFixtures.Required(_theme), NodaTime.Duration.Zero);

    [GlobalCleanup]
    public void Verify() => DigestValidator.RequireEqual(nameof(Measured), _expected, MountFixtures.Digest(nameof(Measured), Measured()));
}

[BenchmarkCategory("Mounting", "Input")]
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
        Mount mount = MountFixtures.Mounted(Rows, TextCorpus.MixedBidi).Next;
        SKRect row = MountFixtures.Row(mount, (uint)(Rows - 2));
        SKPoint at = new(row.MidX, row.MidY);
        (_mount, _input) = Regime switch {
            InputEventRegime.Hover => (mount, new InputEvent.Hover(Some(at))),
            InputEventRegime.Press => (mount, new InputEvent.Pointer(EditPhase.Begin, new PointerSample(at), PointerButton.Primary, Clicks: 1)),
            InputEventRegime.Key => (
                mount.Receive(MountFixtures.Pane, new InputEvent.Perform(Act.Next, new Target.Focused()), NodaTime.Duration.Zero).Next,
                (InputEvent)new InputEvent.Perform(Act.Down, new Target.Focused())),
            InputEventRegime.Wheel => (
                MountFixtures.Mounted(mount.Stage with { Bounds = SKRect.Create(mount.Stage.Bounds.Width, Viewport) }, mount.Theme,
                    new View.Scroll(PhysicalAxis.Vertical, MountFixtures.List(Rows, TextCorpus.MixedBidi))).Next,
                new InputEvent.Scroll(EditPhase.Step, new SKPoint(at.X, Viewport / 2f), new Vector2(0f, 24f))),
        };
        _expected = MountFixtures.Digest(nameof(Receive), Receive());
    }

    [Benchmark]
    public (Mount Next, Output Output) Receive() => ProceduralFixtures.Required(_mount).Receive(MountFixtures.Pane, ProceduralFixtures.Required(_input), NodaTime.Duration.Zero);

    [GlobalCleanup]
    public void Verify() => DigestValidator.RequireEqual(nameof(Receive), _expected, MountFixtures.Digest(nameof(Receive), Receive()));
}

[BenchmarkCategory("Mounting", "Layout", "Typography")]
public class PreferredBenchmarks {
    private Mount? _mount;
    private SKSize _expected;

    [ParamsAllValues]
    public TextCorpus Script { get; init; }

    [Params(12, 120)]
    public int Rows { get; init; }

    [Params(360, 1_280)]
    public int Width { get; init; }

    [GlobalSetup]
    public void Prepare() {
        Seq<Seq<View>> cells = toSeq(Range(0, Rows)).Map(index => Seq<View>(
            new View.Text(ProceduralFixtures.CreateTextCorpus(24, Script, (uint)index + 1)),
            new View.Text(ProceduralFixtures.CreateTextCorpus(256, Script, (uint)index + 101)))).Strict();
        _mount = MountFixtures.Mounted(MountFixtures.Staged(Rows), MountFixtures.Solved(MountFixtures.Appearance(MountFixtures.Culture(Script))),
            new View.Grid(new Tracks(Sizing.Fill, Sizing.Fill), cells)).Next;
        _expected = Preferred();
        DigestValidator.Require(nameof(Preferred), _expected is { Width: > 0f and < float.PositiveInfinity, Height: > 0f and < float.PositiveInfinity });
    }

    [Benchmark]
    public SKSize Preferred()
        => ProceduralFixtures.Required(_mount).Preferred(MountFixtures.Pane, new SKSize(Width, Rows * 200f)).IfNone(static () => throw new InvalidOperationException());

    [GlobalCleanup]
    public void Verify() => DigestValidator.RequireEqual(nameof(Preferred), _expected, Preferred());
}
