using System.Globalization;
using Rasm.Editing;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Skia.Hosting;
using Rasm.Skia.Input;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Mounting;
using Rasm.Skia.Rendering;
using Rasm.Skia.Styling;
using Rasm.Skia.Tests.Rendering;
using Rasm.Skia.Typography;
using SkiaSharp;
using Wacton.Unicolour;
using Wacton.Unicolour.Datasets;
using Xunit;

[assembly: AssemblyFixture(typeof(RasterFixture))]

namespace Rasm.Skia.Tests.Rendering;

// --- [FIXTURES] ------------------------------------------------------------------------

public sealed class RasterFixture : IDisposable {
    private readonly SKColorSpace _srgb = SKColorSpace.CreateSrgb();
    private readonly Shaping _shaping = new();
    private readonly Lazy<SolvedTheme> _theme;

    public RasterFixture() {
        Host = new HostAppearance(
            new ColorScheme(Css.White, new Unicolour("#111111"), new Unicolour("#005FCC")),
            new TextFace { Family = SKTypeface.Default.FamilyName },
            13f,
            22f,
            Rounding.Standard.Share,
            NodaTime.Duration.FromMilliseconds(50),
            new QuantityFormat(CultureInfo.InvariantCulture),
            _shaping);
        _theme = new(() => Theme.Of(Host).Solved(Host).ThrowIfFail());
    }

    // --- [APPEARANCE]

    internal HostAppearance Host { get; }
    internal SolvedTheme Solved => _theme.Value;
    internal SKImageInfo Format => new(0, 0, SKColorType.Rgba8888, SKAlphaType.Premul, _srgb);

    internal Context Context => new(Solved, Phase.Of([]), Tier.Panel, Host.Format, 400f);

    internal static Key Pane { get; } = new Key.Named(nameof(Pane));

    internal static ElementStyle Styled(ViewStyle style) {
        StyleRole role = new();
        return new(role) { Rules = new StyleSheet(HashMap((role, style))) };
    }

    // --- [VIEWS]

    internal static Seq<View> Flattened(View root, Context context)
        => root.Cons((root switch {
            View.Flex flex => flex.Views,
            View.Grid grid => grid.Rows.Flatten(),
            View.List list => list.Keys.Map(list.Element),
            View.Scroll scroll => [scroll.Content],
            View.Layers layers => layers.Views,
            View.Fitted fitted => fitted.First.Cons(fitted.Others),
            View.Overflowing overflowing => overflowing.Views,
            View.Opening opening => [opening.Owner],
            View.Plotted plotted => plotted.Views.Map(static pinned => pinned.View),
            View.Component component => [component.Drawn(context)],
            View.Mark or View.Text or View.Glyph or View.Image or View.Native => [],
        }).Bind(child => Flattened(child, context)));

    internal static Seq<string> Texts(Seq<View> views) => toSeq(views.OfType<View.Text>().Select(static text => text.Content));

    // --- [INPUT]

    internal static InputEvent.Pointer Pointer(EditPhase phase, SKPoint position, int clicks = 1) => new(phase, position, PointerButton.Primary, clicks);

    internal static Func<T, IO<Unit>> Observe<T>(Atom<Seq<T>> events) where T : notnull => value => events.SwapIO(prior => prior.Add(value)).Map(static _ => unit);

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

    internal Mount Over(Stage stage, SolvedTheme? theme = null) => Mount.Over(stage, theme ?? Solved, _shaping);

    internal Mount Stage(SKRect bounds, SolvedTheme? theme = null) => Over(new Stage(bounds, 1f) { Panel = Some((UnitPoint.Start, bounds)) }, theme);

    internal static PaneContent Panel(View view) => new(Pane, new Place.Panel(), Tier.Panel, view) { Entrance = Some<Entrance>(new Entrance.Cut()) };

    // --- [CAPTURE]

    internal Composition Composed(View view, SKRect bounds, SolvedTheme? theme = null) => Composed(Stage(bounds, theme).Show([Panel(view)], NodaTime.Duration.Zero).ThrowIfFail().Next);

    internal static Composition Composed(Mount mount) => Composition.Mounted(mount.Stage.Bounds.Size, mount.Panes, mount.Stage.Bounds.Location);

    // --- [CLEANUP]

    public void Dispose() {
        _shaping.Dispose();
        _srgb.Dispose();
    }
}
