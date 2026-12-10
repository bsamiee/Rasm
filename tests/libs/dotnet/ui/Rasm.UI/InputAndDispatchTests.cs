using System.Numerics;
using CsCheck;
using Rasm.UI.Automation;
using Rasm.UI.Controls.Primitives;
using Rasm.UI.Input;
using Rasm.UI.Layout;
using Rasm.UI.Plotting;
using Rasm.UI.Styling;
using Rasm.UI.Typography;
using SkiaSharp;

namespace Rasm.UI.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class InputAndDispatchTests {

    // --- [EVENTS]

    [Fact]
    public void ShortcutSpelledFormatsModifiersAndKeyNamesForCurrentPlatform() {
        Shortcut enter = new(ConsoleKey.Enter, new KeyModifiers(Primary: true, Alternate: true, Shift: true));
        Shortcut letter = new(ConsoleKey.K, KeyModifiers.Empty with { Primary = true });
        if (OperatingSystem.IsMacOS()) {
            Assert.Equal("⌥⇧⌘↩", enter.Spelled, StringComparer.Ordinal);
            Assert.Equal("⌘K", letter.Spelled, StringComparer.Ordinal);
        }
        else {
            Assert.Equal("Ctrl+Alt+Shift+Enter", enter.Spelled, StringComparer.Ordinal);
            Assert.Equal("Ctrl+K", letter.Spelled, StringComparer.Ordinal);
        }
    }

    [Fact]
    public void InputEventPointedClassifiesSecondaryPrimaryHoverCommitAndCancel() {
        PointerSample sample = new(new SKPoint(12f, 24f));
        KeyModifiers mods = KeyModifiers.Empty with { Shift = true };

        Option<InputEvent> secondary = InputEvent.Pointed(Edit.Of(EditPhase.Begin, sample), primary: false, secondary: true, clicks: 1, mods);
        InputEvent.Perform menu = Assert.IsType<InputEvent.Perform>(secondary.IfNone(static () => throw new InvalidOperationException()));
        Assert.Equal(Act.ShowMenu, menu.Act);
        Assert.Equal(new Input.Target.At(sample.At), menu.Target);
        Assert.Equal(mods, menu.Modifiers);

        Option<InputEvent> primary = InputEvent.Pointed(Edit.Of(EditPhase.Begin, sample), primary: true, secondary: false, clicks: 2, KeyModifiers.Empty);
        InputEvent.Pointer pressed = Assert.IsType<InputEvent.Pointer>(primary.IfNone(static () => throw new InvalidOperationException()));
        Assert.Equal(2, pressed.Clicks);

        Option<InputEvent> hovered = InputEvent.Pointed(Edit.Of(EditPhase.Preview, sample), primary: false, secondary: false, clicks: 0, KeyModifiers.Empty);
        Assert.IsType<InputEvent.Hover>(hovered.IfNone(static () => throw new InvalidOperationException()));

        Assert.True(InputEvent.Pointed(Edit.Of(EditPhase.Commit, sample), primary: false, secondary: false, clicks: 0, KeyModifiers.Empty).IsNone);
        Assert.IsType<InputEvent.Pointer>(InputEvent.Pointed(Edit.Cancel<PointerSample>(), primary: false, secondary: false, clicks: 0, KeyModifiers.Empty).IfNone(static () => throw new InvalidOperationException()));
    }

    [Fact]
    public void InputEventKeyedResolvesElementShortcutBeforeDefaultKeyBindings() {
        using Shaping shaping = new();
        Shortcut shortcut = new(ConsoleKey.S, KeyModifiers.Empty with { Primary = true });
        View save = new Part.Press(static _ => IO.pure(unit)).Drawn(new View.Box {
            Key = new Key.Named("save"),
            Width = new Sizing.Fixed(60f),
            Height = new Sizing.Fixed(24f),
            Accessible = new Accessible { Shortcut = shortcut },
        });
        Mount mounted = Mount.Create(CoreStateTests.DefaultHost(), StyleSheet.Base, save, shaping).ThrowIfFail();

        InputEvent.Perform matched = Assert.IsType<InputEvent.Perform>(InputEvent.Keyed(Some(mounted), shortcut).IfNone(static () => throw new InvalidOperationException()));
        Assert.Equal(Act.Press, matched.Act);
        Assert.IsType<Input.Target.Element>(matched.Target);

        InputEvent.Perform shiftTab = Assert.IsType<InputEvent.Perform>(InputEvent.Keyed(None, new Shortcut(ConsoleKey.Tab, KeyModifiers.Empty with { Shift = true })).IfNone(static () => throw new InvalidOperationException()));
        Assert.Equal(Act.Previous, shiftTab.Act);
        Assert.IsType<Input.Target.Focused>(shiftTab.Target);
    }

    // --- [GESTURES_AND_SESSION]

    [Fact]
    public void GestureMagnifyComposesMultiplicativelyAndPressEnforcesSlop() {
        Gen.Float[-0.4f, 2f].Select(Gen.Float[-0.4f, 2f], Gen.Float[-0.4f, 2f]).Sample(static (m1, m2, m3) => {
            SKPoint origin = SKPoint.Empty;
            Gesture.Magnify g1 = new(origin, m1);
            Gesture.Magnify g2 = new(origin, m2);
            Gesture.Magnify g3 = new(origin, m3);

            Gesture.Magnify left = Assert.IsType<Gesture.Magnify>(g1.Accumulated(g2).Bind(g => g.Accumulated(g3)).IfNone(static () => throw new InvalidOperationException()));
            Gesture.Magnify right = Assert.IsType<Gesture.Magnify>(g1.Accumulated(g2.Accumulated(g3).IfNone(static () => throw new InvalidOperationException())).IfNone(static () => throw new InvalidOperationException()));
            float expected = ((1f + m1) * (1f + m2) * (1f + m3)) - 1f;
            Assert.Equal(expected, left.Magnification, precision: 3);
            Assert.Equal(left.Magnification, right.Magnification, precision: 3);
        });

        Gesture.Press start = new(new SKPoint(10f, 10f), None, 1);
        Gesture.Press withinSlop = start.Updated(new PointerSample(new SKPoint(11f, 11f)), slop: 5f);
        Assert.True(withinSlop.Dragged.IsNone);

        Gesture.Press beyondSlop = withinSlop.Updated(new PointerSample(new SKPoint(20f, 10f)), slop: 5f);
        Assert.Equal(Some(new SKPoint(20f, 10f)), beyondSlop.Dragged);
        Assert.Single(beyondSlop.Trail);
    }

    [Fact]
    public async Task SessionEmitsBeginPreviewCommitCancelOnReturnAndAbort() {
        Atom<Seq<Edit<int>>> log = Atom(Seq<Edit<int>>());
        Session<int> session = new(
            Start: 10,
            Receivers: [Receiver<int>.Of(static x => x, edit => Some(IO.lift(() => { log.Swap(prior => prior.Add(edit)); return unit; })))],
            Cursor: CursorShape.Grab) {
            Step = static (start, gesture) => gesture is Gesture.Press press ? Some(start + (int)(press.At.X - press.From.X)) : None,
        };

        Reply began = session.Began(new Gesture.Press(new SKPoint(0f, 0f), None, 1)).IfNone(static () => throw new InvalidOperationException());
        Assert.Empty(began.Effects);

        Track track1 = began.Track.IfNone(static () => throw new InvalidOperationException());
        Reply moved1 = track1.Moved(new Gesture.Press(new SKPoint(0f, 0f), Some(new SKPoint(5f, 0f)), 1));
        Track track2 = moved1.Track.IfNone(static () => throw new InvalidOperationException());
        Assert.Equal(CursorShape.Grabbing, track2.Cursor);

        Reply moved2 = track2.Moved(new Gesture.Press(new SKPoint(0f, 0f), Some(new SKPoint(8f, 0f)), 1));
        Track track3 = moved2.Track.IfNone(static () => throw new InvalidOperationException());

        Seq<IO<Unit>> committed = track3.Released(new Gesture.Press(new SKPoint(0f, 0f), Some(new SKPoint(8f, 0f)), 1) { Ended = true });
        foreach (IO<Unit> effect in moved1.Effects + moved2.Effects + committed)
            await effect.RunAsync(TestContext.Current.CancellationToken);

        Assert.Equal([Edit.Of(EditPhase.Begin, 15), Edit.Of(EditPhase.Preview, 18), Edit.Of(EditPhase.Commit, 18)], log.Value);

        log.Swap(static _ => []);
        foreach (IO<Unit> effect in track3.Released(new Gesture.Press(new SKPoint(0f, 0f), Some(new SKPoint(0f, 0f)), 1) { Ended = true }))
            await effect.RunAsync(TestContext.Current.CancellationToken);
        Assert.Equal([Edit.Cancel<int>()], log.Value);

        log.Swap(static _ => []);
        foreach (IO<Unit> effect in track3.Cancelled())
            await effect.RunAsync(TestContext.Current.CancellationToken);
        Assert.Equal([Edit.Cancel<int>()], log.Value);
    }

    // --- [ROUTING_AND_DRAG_DROP]

    [Fact]
    public void RoutingTraversedCyclesRespectsCompositeSelectionAndTowardNavigatesSpatially() {
        static AutomationElement Leaf(string name, bool selected = false) =>
            new([new Key.Named(name)], AccessRole.Button, Accessible.Empty, [Act.Press], selected ? [StyleState.Selected] : [], SKRect.Create(0f, 0f, 20f, 20f), []);

        Seq<Seq<AutomationElement>> stops = [
            [Leaf("first")],
            [Leaf("group-a"), Leaf("group-b", selected: true)],
            [Leaf("last")],
        ];

        Assert.True(Routing.Traversed([], None, 1, cycles: true).IsNone);
        Assert.Equal(Some(Seq<Key>(new Key.Named("first"))), Routing.Traversed(stops, None, 1, cycles: false));
        Assert.Equal(Some(Seq<Key>(new Key.Named("group-b"))), Routing.Traversed(stops, Some(Seq<Key>(new Key.Named("first"))), 1, cycles: false));
        Assert.True(Routing.Traversed(stops, Some(Seq<Key>(new Key.Named("last"))), 1, cycles: false).IsNone);
        Assert.Equal(Some(Seq<Key>(new Key.Named("first"))), Routing.Traversed(stops, Some(Seq<Key>(new Key.Named("last"))), 1, cycles: true));

        SKRect origin = SKRect.Create(0f, 0f, 40f, 40f);
        Seq<(string Item, SKRect Frame)> candidates = [
            ("right-aligned", SKRect.Create(60f, 0f, 40f, 40f)),
            ("right-offset", SKRect.Create(50f, 80f, 40f, 40f)),
            ("below", SKRect.Create(0f, 60f, 40f, 40f)),
        ];
        Assert.Equal(Some("right-aligned"), Routing.Toward(origin, candidates, new Bearing(PhysicalAxis.Horizontal, 1, Granularity.Step)));
        Assert.Equal(Some("below"), Routing.Toward(origin, candidates, new Bearing(PhysicalAxis.Vertical, 1, Granularity.Step)));
        Assert.True(Routing.Toward(origin, candidates, new Bearing(PhysicalAxis.Horizontal, -1, Granularity.Step)).IsNone);

        SKRect zeroOrigin = SKRect.Create(10f, 10f, 0f, 0f);
        Assert.Equal(Some("right-aligned"), Routing.Toward(zeroOrigin, candidates, new Bearing(PhysicalAxis.Horizontal, 1, Granularity.Step)));
    }

    [Theory]
    [InlineData(0.0f, false, "Before")]
    [InlineData(0.49f, false, "Before")]
    [InlineData(0.50f, false, "After")]
    [InlineData(1.0f, false, "After")]
    [InlineData(0.0f, true, "Before")]
    [InlineData(0.32f, true, "Before")]
    [InlineData(0.50f, true, "Inside")]
    [InlineData(0.68f, true, "After")]
    [InlineData(1.0f, true, "After")]
    public void PlacementAtSplitsUnitIntervalIntoTwoOrThreeBands(float value, bool nests, string expectedName) {
        Placement actual = Placement.At(Fraction.Validated(value).ThrowIfFail(), nests);
        Placement expected = expectedName switch {
            "Before" => Placement.Before,
            "Inside" => Placement.Inside,
            _ => Placement.After,
        };
        Assert.Equal(expected, actual);
    }

    // --- [DISPATCH_END_TO_END]

    [Fact]
    public async Task MountReceiveDispatchesPressDropModalDismissAndPlotCrosshairWalking() {
        using Shaping shaping = new();
        Atom<int> clicks = Atom(0);
        Atom<Option<(string Text, Placement Where)>> dropped = Atom(Option<(string Text, Placement Where)>.None);
        Atom<int> dismissed = Atom(0);

        View button = new Part.Press(_ => IO.lift(() => { clicks.Swap(static n => n + 1); return unit; })).Drawn(new View.Box {
            Key = new Key.Named("btn"),
            Role = StyleRole.Button,
            Width = new Sizing.Fixed(80f),
            Height = new Sizing.Fixed(30f),
        });
        View dropZone = new View.Flex(PhysicalAxis.Vertical, [
            new View.Box { Key = new Key.Named("row"), Width = new Sizing.Fixed(100f), Height = new Sizing.Fixed(40f) },
        ]) {
            Key = new Key.Named("zone"),
            Drop = Drop.Of<Transfer.Text>((text, _, where) => IO.lift(() => { dropped.Swap(_ => Some((text.Value, where))); return unit; })) with { Nests = true },
        };
        View plot = new View.Plot(PlotPlane.Cartesian.Unit, [
            new View.Mark(new Figure.Path([new Vector2(0f, 0f), new Vector2(0.5f, 0.5f), new Vector2(1f, 1f)])) {
                Key = new Key.Named("series"),
                Accessible = new Accessible { Label = "Signal" },
            },
        ]) {
            Key = new Key.Named("plot"),
            Width = new Sizing.Fixed(100f),
            Height = new Sizing.Fixed(80f),
            Part = new Part.Press(static _ => IO.pure(unit)),
            Accessible = new Accessible { Role = AccessRole.Group },
            Crosshair = Some<Func<Nearest, View>>(static _ => new View.Box { Width = new Sizing.Fixed(4f), Height = new Sizing.Fixed(4f) }),
        };
        View root = new View.Flex(PhysicalAxis.Vertical, [button, dropZone, plot]) { Key = new Key.Named("root") };
        Mount mounted = Mount.Create(CoreStateTests.DefaultHost(size: new SKSize(300f, 240f)), StyleSheet.Empty, root, shaping).ThrowIfFail();

        Mount down = mounted.Receive(new InputEvent.Pointer(Edit.Of(EditPhase.Begin, new PointerSample(new SKPoint(20f, 15f))), 1), Duration.FromMilliseconds(10));
        Mount upOutside = down.Receive(new InputEvent.Pointer(Edit.Of(EditPhase.Commit, new PointerSample(new SKPoint(250f, 200f))), 1), Duration.FromMilliseconds(20));
        foreach (IO<Unit> effect in upOutside.Output.Effects.IfNone([]))
            await effect.RunAsync(TestContext.Current.CancellationToken);
        Assert.Equal(0, clicks.Value);

        Mount down2 = upOutside.Receive(new InputEvent.Pointer(Edit.Of(EditPhase.Begin, new PointerSample(new SKPoint(20f, 15f))), 1), Duration.FromMilliseconds(30));
        Mount upInside = down2.Receive(new InputEvent.Pointer(Edit.Of(EditPhase.Commit, new PointerSample(new SKPoint(20f, 15f))), 1), Duration.FromMilliseconds(40));
        foreach (IO<Unit> effect in upInside.Output.Effects.IfNone([]))
            await effect.RunAsync(TestContext.Current.CancellationToken);
        Assert.Equal(1, clicks.Value);

        Mount afterDrop = upInside.Receive(new InputEvent.Drop(new SKPoint(20f, 50f), Edit.Of(EditPhase.Commit, (Transfer)new Transfer.Text("hello"))), Duration.FromMilliseconds(50));
        foreach (IO<Unit> effect in afterDrop.Output.Effects.IfNone([]))
            await effect.RunAsync(TestContext.Current.CancellationToken);
        Assert.Equal(Some(("hello", Placement.Inside)), dropped.Value);

        Mount focusedPlot = afterDrop.Receive(new InputEvent.Pointer(Edit.Of(EditPhase.Begin, new PointerSample(new SKPoint(20f, 100f))), 1), Duration.FromMilliseconds(60))
            .Receive(new InputEvent.Pointer(Edit.Of(EditPhase.Commit, new PointerSample(new SKPoint(20f, 100f))), 1), Duration.FromMilliseconds(70));
        Mount walked = focusedPlot.Receive(new InputEvent.Perform(Act.Right, new Input.Target.Focused()), Duration.FromMilliseconds(80));
        Assert.Contains(walked.Output.Notices, static notice => notice is AccessibilityNotice.Announced { Text: var text } && text.Contains("Signal", StringComparison.Ordinal));

        View withModal = new View.Overlay(root, [
            new View.Layer(new View.Box { Key = new Key.Named("dlg"), Width = new Sizing.Fixed(60f), Height = new Sizing.Fixed(40f) }) {
                Key = new Key.Named("modal"),
                Anchor = None,
                Modal = true,
                Dismissed = IO.lift(() => { dismissed.Swap(static n => n + 1); return unit; }),
            },
        ]);
        Mount modalMounted = Mount.Create(CoreStateTests.DefaultHost(size: new SKSize(300f, 240f)), StyleSheet.Empty, withModal, shaping).ThrowIfFail();
        Mount cancelled = modalMounted.Receive(new InputEvent.Perform(Act.Cancel, new Input.Target.Focused()), Duration.FromMilliseconds(90));
        foreach (IO<Unit> effect in cancelled.Output.Effects.IfNone([]))
            await effect.RunAsync(TestContext.Current.CancellationToken);
        Assert.Equal(1, dismissed.Value);
    }
}
