using System.Globalization;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Editing.Values;
using Rasm.UI.Hosting;
using Rasm.UI.Input;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Mounting;
using Rasm.UI.Rendering;
using Rasm.UI.Styling;
using Rasm.UI.Tests.Rendering;
using Rasm.UI.Typography;
using SkiaSharp;
using Wacton.Unicolour;
using Wacton.Unicolour.Datasets;
using Xunit;

[assembly: AssemblyFixture(typeof(RasterFixture))]

namespace Rasm.UI.Tests.Rendering;

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class RasterFixture : IDisposable {

    // --- [RESOURCES]

    private readonly SKColorSpace _srgb = SKColorSpace.CreateSrgb();
    private readonly Shaping _shaping = new();
    private readonly Lazy<SolvedTheme> _theme;

    public RasterFixture() {
        Host = new HostAppearance(
            new Palette(Css.White, new Unicolour("#111111"), new Unicolour("#005FCC")),
            new TextFace { Family = "Helvetica" },
            13f,
            22f,
            Rounding.Standard.Share,
            NodaTime.Duration.FromMilliseconds(50),
            new QuantityFormat(CultureInfo.InvariantCulture),
            _shaping);
        _theme = new(() => Rasm.UI.Styling.Theme.Of(Host).Solved(Host).ThrowIfFail());
    }

    // --- [APPEARANCE]

    internal HostAppearance Host { get; }
    internal SolvedTheme Theme => _theme.Value;
    internal SKImageInfo Format => new(0, 0, SKColorType.Rgba8888, SKAlphaType.Premul, _srgb);

    internal Context Context => new(Theme, Phase.Of([]), Tier.Panel, Host.Format, 400f);

    internal static Key Pane { get; } = new Key.Named(nameof(Pane));

    // --- [INPUT]

    internal static InputEvent.Pointer Pointer(EditPhase phase, SKPoint position, int clicks = 1) => new(phase, position, PointerButton.Primary, clicks);

    internal static Func<T, IO<Unit>> Observe<T>(Atom<Seq<T>> events) where T : notnull
        => value => events.SwapIO(prior => prior.Add(value)).Map(static _ => unit);

    internal static T Latest<T>(Atom<Seq<Edit<T>>> events, T initial) where T : notnull
        => events.Value.Rev().Choose(static edit => edit.Value).Head.IfNone(initial);

    internal static SKRect Framed(Mount mount, Key key)
        => Assert.Single(mount.Spoken[Pane].Flattened, node => node.Key is Key.Path { Segments: var path } && path.Last == Some(key)).Frame;

    internal static Sizing.Fixed Fixed(float points) => new(new Metric.Points(points));

    // --- [MOUNTING]

    internal Mount Open(View view, SKSize size)
        => Show(Over(new Stage(SKRect.Create(size), 1f)), view, NodaTime.Duration.Zero);

    internal static Mount Show(Mount mount, View view, NodaTime.Duration now)
        => mount.Show([new PaneContent(Pane, new Place.Floating(UnitPoint.Start), Tier.Panel, view) { Width = Sizing.Fill }], now)
            .ThrowIfFail().Next;

    internal static Mount Dispatch(Mount mount, params (InputEvent Event, int At, Option<Func<View>> Rebuild)[] steps) {
        using EnvIO scope = EnvIO.New(token: TestContext.Current.CancellationToken);
        return steps.Aggregate(mount, (current, step) => {
            NodaTime.Duration now = NodaTime.Duration.FromMilliseconds(step.At);
            (Mount next, Output output) = current.Receive(Pane, step.Event, now);
            output.Effects.Iter(effect => effect.Run(scope));
            return step.Rebuild.Map(rebuild => Show(next, rebuild(), now + NodaTime.Duration.FromMilliseconds(1))).IfNone(next);
        });
    }

    internal Mount Over(Stage stage, SolvedTheme? theme = null)
        => Mount.Over(stage, theme ?? Theme, _shaping);

    internal Mount Stage(SKRect bounds, SolvedTheme? theme = null)
        => Over(new Stage(bounds, 1f) { Panel = Some((UnitPoint.Start, bounds)) }, theme);

    internal static PaneContent Panel(View view)
        => new(Pane, new Place.Panel(), Tier.Panel, view) { Entrance = Some<Entrance>(new Entrance.Cut()) };

    // --- [CAPTURE]

    internal Composition Composed(View view, SKRect bounds, SolvedTheme? theme = null)
        => Composed(Stage(bounds, theme).Show([Panel(view)], NodaTime.Duration.Zero).ThrowIfFail().Next);

    internal static Composition Composed(Mount mount)
        => new(mount.Stage.Bounds.Size, mount.Panes.Map(static pane => (pane.Painting, pane.Frame, pane.Opacity)));

    // --- [LIFETIME]

    public void Dispose() {
        _shaping.Dispose();
        _srgb.Dispose();
    }
}
