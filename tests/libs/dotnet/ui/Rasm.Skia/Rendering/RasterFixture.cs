using Rasm.Editing;
using Rasm.Editing.Values;
using Rasm.Skia.Hosting;
using Rasm.Skia.Input;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Mounting;
using Rasm.Skia.Rendering;
using Rasm.Skia.Styling;
using Rasm.Skia.Tests.Rendering;
using Rasm.Testing;
using SkiaSharp;
using Xunit;

[assembly: AssemblyFixture(typeof(RasterFixture))]

namespace Rasm.Skia.Tests.Rendering;

// --- [FIXTURES] ------------------------------------------------------------------------

public sealed class RasterFixture : IDisposable {
    private readonly SKColorSpace _srgb = SKColorSpace.CreateSrgb();
    private readonly ViewFixture _views = new();

    // --- [APPEARANCE]

    internal HostAppearance Host => _views.Host;
    internal SolvedTheme Solved => _views.Solved;
    internal Context Context => _views.Context;
    internal SKImageInfo Format => new(0, 0, SKColorType.Rgba8888, SKAlphaType.Premul, _srgb);

    internal static Key Pane { get; } = new Key.Named(nameof(Pane));

    internal static ElementStyle Styled(ViewStyle style) {
        StyleRole role = new();
        return new(role) { Rules = new StyleSheet(HashMap((role, style))) };
    }

    // --- [INPUT]

    internal static InputEvent.Pointer Pointer(EditPhase phase, SKPoint position, int clicks = 1) => new(phase, position, PointerButton.Primary, clicks);

    internal static T Latest<T>(Atom<Seq<Edit<T>>> events, T initial) where T : notnull => events.Value.Rev().Choose(static edit => edit.Value).Head.IfNone(initial);

    internal static SKRect Framed(Mount mount, Key key) => Assert.Single(mount.Spoken[Pane].Flattened, node => node.Key is Key.Path { Segments: var path } && path.Last == Some(key)).Frame;

    internal static Sizing.Fixed Fixed(float points) => new(new StyleLength(points));

    // --- [MOUNTING]

    internal Mount Open(View view, SKSize size) => Show(Over(new Stage(SKRect.Create(size), 1f)), view, NodaTime.Duration.Zero);

    internal static Mount Show(Mount mount, View view, NodaTime.Duration now)
        => mount.Show([new PaneContent(Pane, new Place.Floating(UnitPoint.Start), Tier.Panel, view) { Width = Sizing.Fill }], now)
            .ThrowIfFail().Next;

    internal static Mount Dispatch(Mount mount, params (InputEvent Event, int At, Option<Func<View>> Rebuild)[] steps) {
        using EnvIO scope = EnvIO.New(token: TestContext.Current.CancellationToken);
        return steps.Aggregate(mount, (current, step) => {
            NodaTime.Duration now = NodaTime.Duration.FromMilliseconds(step.At);
            (Mount next, Dispatch output) = current.Receive(Pane, step.Event, now);
            output.Effects.Iter(effect => effect.Run(scope));
            return step.Rebuild.Map(rebuild => Show(next, rebuild(), now + NodaTime.Duration.FromMilliseconds(1))).IfNone(next);
        });
    }

    internal Mount Over(Stage stage, SolvedTheme? theme = null) => Mount.Over(stage, theme ?? Solved, Host.Shaping);

    internal Mount Stage(SKRect bounds, SolvedTheme? theme = null) => Over(new Stage(bounds, 1f) { Panel = Some((UnitPoint.Start, bounds)) }, theme);

    internal static PaneContent Panel(View view) => new(Pane, new Place.Panel(), Tier.Panel, view) { Entrance = Some<Entrance>(new Entrance.Cut()) };

    // --- [CAPTURE]

    internal Composition Composed(View view, SKRect bounds, SolvedTheme? theme = null) => Composed(Stage(bounds, theme).Show([Panel(view)], NodaTime.Duration.Zero).ThrowIfFail().Next);

    internal static Composition Composed(Mount mount) => Composition.Mounted(mount.Stage.Bounds.Size, mount.Panes, mount.Stage.Bounds.Location);

    // --- [CLEANUP]

    public void Dispose() {
        _views.Dispose();
        _srgb.Dispose();
    }
}
