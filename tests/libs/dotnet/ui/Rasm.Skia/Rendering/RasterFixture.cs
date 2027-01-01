using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Skia.Hosting;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Panels;
using Rasm.Skia.Rendering;
using Rasm.Skia.Sessions;
using Rasm.Skia.Styling;
using Rasm.Skia.Tests.Rendering;
using Rasm.Testing;
using SkiaSharp;
using Xunit;

[assembly: AssemblyFixture(typeof(RasterFixture))]

namespace Rasm.Skia.Tests.Rendering;

// --- [FIXTURES] ------------------------------------------------------------------------

public sealed class RasterFixture : IDisposable {
    internal static Key Pane { get; } = new Key.Named(nameof(Pane));

    private readonly SKColorSpace _srgb = SKColorSpace.CreateSrgb();
    private readonly SKSurfaceProperties _properties = new(SKPixelGeometry.Unknown);
    private readonly ViewFixture _views = new();

    // --- [APPEARANCE]

    internal HostAppearance Host => _views.Host;
    internal SolvedTheme Solved => _views.Solved;
    internal BuildContext Context => _views.Context;
    internal SKImageInfo Format => new(0, 0, SKColorType.Rgba8888, SKAlphaType.Premul, _srgb);

    internal static ElementStyle Styled(ViewStyle style) {
        StyleRole role = new();
        return new(role) { Rules = new StyleSheet(HashMap((role, style))) };
    }

    // --- [INPUT]

    internal static Snapshot<T> Held<T>(T state, Func<Edit<T>, IO<Unit>>? edited = null) where T : notnull
        => new([state], (_, edit) => edited?.Invoke(edit) ?? unitIO);

    internal static Bound<T> Recorded<T>(Key key, string name, Option<T> value, Atom<Seq<Edit<T>>> edits) where T : notnull
        => new(key, name, value, DrawnViews.Observe(edits)) { Settable = true };

    internal static InputEvent.Pointer Pointer(EditPhase phase, SKPoint position, int clicks = 1) => new(phase, position, PointerButton.Primary, clicks);
    internal static T Latest<T>(Atom<Seq<Edit<T>>> events, T initial) where T : notnull => events.Value.Rev().Choose(static edit => edit.Value).Head.IfNone(initial);
    internal static SKRect Framed(Mount mount, Key key) => Assert.Single(mount.Accessibility[Pane].Flattened, node => node.Key is Key.Path { Segments: var path } && path.Last == Some(key)).Frame;

    // --- [LAYOUT]

    internal static Sizing.Fixed Fixed(float points) => new(new StyleLength(points));

    // --- [MOUNTING]

    internal static PaneContent Panel(View view) => new(Pane, new Place.Panel(), Tier.Panel, view) { Entrance = Some<Entrance>(new Entrance.Cut()) };

    internal static Mount Show(Mount mount, View view, NodaTime.Duration now)
        => mount.Show([new PaneContent(Pane, new Place.Floating(UnitPoint.Start), Tier.Panel, view) { Width = Sizing.Fill }], now)
            .ThrowIfFail().Next;

    internal static Mount Dispatch(Mount mount, params (InputEvent Event, int At)[] steps) {
        using EnvIO scope = EnvIO.New(token: TestContext.Current.CancellationToken);
        return steps.Aggregate(mount, (current, step) => {
            (Mount next, Dispatch output) = current.Receive(Pane, step.Event, NodaTime.Duration.FromMilliseconds(step.At));
            output.Effects.Iter(effect => effect.Run(scope));
            return next;
        });
    }

    internal Mount Over(Stage stage, SolvedTheme? theme = null) => Mount.Over(stage, theme ?? Solved, Host.Fonts);
    internal Mount Stage(SKRect bounds, SolvedTheme? theme = null) => Over(new Stage(bounds, 1f) { Panel = Some((UnitPoint.Start, bounds)) }, theme);
    internal Mount Open(View view, SKSize size, SolvedTheme? theme = null) => Show(Over(new Stage(SKRect.Create(size), 1f), theme), view, NodaTime.Duration.Zero);

    // --- [CAPTURE]

    internal PaneRenderer Renderer(SKImageInfo info) => new(new PaintDevice.Raster(), info, _properties);
    internal ViewRenderer Still(View view, SKRect bounds, SolvedTheme? theme = null) => view.Renderer(theme ?? Solved, bounds.Size, Tier.Panel).ThrowIfFail();

    internal ImageSource.Still Solid(SKRect bounds, SKColor color)
        => new(Snapshots.Draw(Format.WithSize(SKRectI.Round(bounds).Size), canvas => canvas.Clear(color)));

    internal T Read<T>(View view, SKRect bounds, Func<SKPixmap, T> read, float scale = 1f, SolvedTheme? theme = null) {
        using SKImage image = Still(view, bounds, theme).Image(Format, scale).Run();
        using SKPixmap pixels = image.PeekPixels();
        return read(pixels);
    }

    // --- [CLEANUP]

    public void Dispose() {
        _views.Dispose();
        _properties.Dispose();
        _srgb.Dispose();
    }
}
