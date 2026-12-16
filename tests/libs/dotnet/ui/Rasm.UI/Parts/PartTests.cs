using System.Numerics;
using CsCheck;
using Rasm.Traversals;
using Rasm.UI.Accessibility;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Values;
using Rasm.UI.Input;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Mounting;
using Rasm.UI.Parts;
using Rasm.UI.Plotting;
using Rasm.UI.Styling;
using Rasm.UI.Tests.Styling;
using Rasm.UI.Typography;
using SkiaSharp;
using Xunit;

namespace Rasm.UI.Tests.Parts;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class PartTests {

    // --- [FIXTURES]

    private static readonly Key s_pane = new Key.Named("pane");

    private static Mount Mounted(Shaping shaping, View content)
        => Shown(Mount.Over(new Stage(SKRect.Create(400f, 300f), 1f), ThemeTests.Solved(ThemeTests.Appearance(shaping)), shaping), content, 0);

    private static Mount Shown(Mount mount, View content, int at)
        => mount.Show([new PaneContent(s_pane, new Place.Floating(UnitPoint.Start), Tier.Panel, new View.Layers(content)) { Width = Sizing.Fill }], NodaTime.Duration.FromMilliseconds(at))
            .ThrowIfFail().Next;

    private static Mount Send(Mount mount, params (InputEvent Event, int At, Option<Func<View>> Rebuild)[] steps)
        => steps.Aggregate(mount, static (current, step) => {
            (Mount next, Output output) = current.Receive(s_pane, step.Event, NodaTime.Duration.FromMilliseconds(step.At));
            output.Effects.Iter(static effect => effect.Run());
            return step.Rebuild.Map(rebuild => Shown(next, rebuild(), step.At + 1)).IfNone(next);
        });

    private static SKRect Framed(Mount mount, Key key)
        => mount.Spoken.Find(s_pane).Bind(tree => tree.Flattened.Find(node => node.Key is Key.Path { Segments: var path } && path.Last == Some(key))).Map(static node => node.Frame)
            .IfNone(() => throw new InvalidOperationException($"{key.Identifier} is not shown"));

    private static InputEvent.Pointer Pointer(EditPhase phase, SKPoint at, int clicks = 1) => new(phase, new PointerSample(at), PointerButton.Primary, clicks);

    private static Sizing.Fixed Fixed(float points) => new(new Metric.Points(points));

    private static Func<T, IO<Unit>> Observe<T>(Atom<Seq<T>> events) where T : notnull => value => events.SwapIO(prior => prior.Add(value)).Map(static _ => unit);

    private static T Latest<T>(Atom<Seq<Edit<T>>> events, T initial) where T : notnull => events.Value.Rev().Choose(static edit => edit.Value).Head.IfNone(initial);

    private static float Width(UnitRect rect) => (float)rect.High.X - (float)rect.Low.X;

    private static float Height(UnitRect rect) => (float)rect.High.Y - (float)rect.Low.Y;

    // --- [PRESSES]

    [Fact]
    public void PartPressAndPartChooseRespondToPointerAndKeyboardThroughMount() {
        using Shaping shaping = new();
        Key btn = new Key.Named("btn");
        Atom<Seq<SKRect>> presses = Atom(Seq<SKRect>());
        View button = new View.Flex(PhysicalAxis.Vertical, new View.Layers {
            Key = btn,
            BoxSizing = new BoxSizing(Fixed(80f), Fixed(30f)),
            Behavior = Behavior.None with { Part = new Part.Press(Observe(presses)) },
            Spoken = Accessible.Derived with { Role = AccessRole.Button },
        });
        Mount btnMount = Mounted(shaping, button);
        SKRect btnFrame = Framed(btnMount, btn);
        SKPoint center = new(btnFrame.MidX, btnFrame.MidY);
        Mount pressed = Send(btnMount, (Pointer(EditPhase.Begin, center), 10, None), (Pointer(EditPhase.Commit, center), 20, None));
        Assert.Single(presses.Value);

        _ = Send(pressed, (Pointer(EditPhase.Begin, center), 30, None), (Pointer(EditPhase.Commit, new SKPoint(250f, 250f)), 40, None));
        Assert.Single(presses.Value);

        Key k1 = new Key.Named("k1");
        Key k2 = new Key.Named("k2");
        Key k3 = new Key.Named("k3");
        Seq<Key> keys = [k1, k2, k3];
        Atom<Seq<Edit<Selection>>> choices = Atom(Seq<Edit<Selection>>());
        Atom<Seq<Edit<Seq<Key>>>> orders = Atom(Seq<Edit<Seq<Key>>>());
        Func<View> choose = () => new Part.Choose(keys,
            new Bound<Selection>(new Key.Named("choice"), "Choice", Some(Latest(choices, Selection.Unselected)), Observe(choices)) { Settable = true }) {
            Order = new Bound<Seq<Key>>(new Key.Named("order"), "Order", Some(Latest(orders, keys)), Observe(orders)) { Settable = true },
            Removable = true,
        }.Drawn(member => new View.Flex(PhysicalAxis.Vertical, keys.Map(key => member(new View.Layers { BoxSizing = new BoxSizing(Fixed(100f), Fixed(24f)) }, key))));

        Mount choiceMount = Mounted(shaping, choose());
        SKRect firstFrame = Framed(choiceMount, k1);
        SKPoint first = new(firstFrame.MidX, firstFrame.MidY);
        Mount chosen = Send(choiceMount, (Pointer(EditPhase.Begin, first), 10, None), (Pointer(EditPhase.Commit, first), 20, Some(choose)));
        Assert.True(Latest(choices, Selection.Unselected).Holds(k1));

        Mount selected = Send(chosen, (new InputEvent.Perform(Act.SelectAll, new Target.Focused()), 30, Some(choose)));
        Assert.True(keys.ForAll(Latest(choices, Selection.Unselected).Holds));

        _ = Send(selected, (new InputEvent.Perform(Act.Delete, new Target.Focused()), 40, Some(choose)));
        Assert.Empty(Latest(orders, keys));
    }

    // --- [DRAGS]

    [Fact]
    public void PartDragDragsResetsAndIncrementsThroughMount() {
        using Shaping shaping = new();
        const float Initial = 20f;
        Key track = new Key.Named("track");
        PlotPlane.Track plane = new(PhysicalAxis.Horizontal, new Axis.Linear(new AxisRange(0f, 100f)));
        Atom<Seq<Edit<float>>> moves = Atom(Seq<Edit<float>>());
        Func<View> drag = () => new View.Flex(PhysicalAxis.Vertical,
            new Part.Drag<float>(new Bound<float>(new Key.Named("value"), "Value", Some(Latest(moves, Initial)), Observe(moves)) { Default = Some(50f), Settable = true },
                Grips.Along(plane, Lens.identity<float>())).Drawn(plane, new View.Layers()) with {
                Key = track,
                BoxSizing = new BoxSizing(Fixed(200f), Fixed(40f)),
                Spoken = Accessible.Derived with { Role = AccessRole.Group },
            });

        Mount mount = Mounted(shaping, drag());
        SKRect frame = Framed(mount, track);
        SKPoint target = new(frame.Left + 120f, frame.MidY);
        Mount dragged = Send(mount,
            (Pointer(EditPhase.Begin, new SKPoint(frame.Left + 40f, frame.MidY)), 10, None),
            (Pointer(EditPhase.Preview, new SKPoint(frame.Left + 80f, frame.MidY)), 15, Some(drag)),
            (Pointer(EditPhase.Preview, target), 20, Some(drag)),
            (Pointer(EditPhase.Commit, target), 30, Some(drag)));
        Seq<EditPhase> phases = moves.Value.Map(static edit => edit.Phase);
        Assert.Contains(EditPhase.Begin, phases);
        Assert.Contains(EditPhase.Preview, phases);
        Assert.Contains(EditPhase.Commit, phases);
        Assert.InRange(Latest(moves, Initial), 55f, 65f);

        Mount reset = Send(dragged, (Pointer(EditPhase.Begin, target, clicks: 2), 40, None), (Pointer(EditPhase.Commit, target, clicks: 2), 50, Some(drag)));
        Assert.Equal(50f, Latest(moves, Initial), 3);

        _ = Send(reset, (new InputEvent.Perform(Act.Right, new Target.Focused()), 60, Some(drag)));
        Assert.True(Latest(moves, Initial) > 50f);
    }

    [Fact]
    public void PartDragStepsWithTheDeviceDirectionWhenScrollingIsInverted() {
        using Shaping shaping = new();
        const float Initial = 20f;
        Key track = new Key.Named("track");
        PlotPlane.Track plane = new(PhysicalAxis.Horizontal, new Axis.Linear(new AxisRange(0f, 100f)));
        float Stepped(InputEvent.Scroll scroll) {
            Atom<Seq<Edit<float>>> moves = Atom(Seq<Edit<float>>());
            Mount mount = Mounted(shaping, new View.Flex(PhysicalAxis.Vertical,
                new Part.Drag<float>(new Bound<float>(new Key.Named("value"), "Value", Some(Initial), Observe(moves)) { Settable = true },
                    Grips.Along(plane, Lens.identity<float>())).Drawn(plane, new View.Layers()) with {
                    Key = track,
                    BoxSizing = new BoxSizing(Fixed(200f), Fixed(40f)),
                    Spoken = Accessible.Derived with { Role = AccessRole.Group },
                }));
            SKRect frame = Framed(mount, track);
            _ = Send(mount, (scroll with { At = new SKPoint(frame.Left + 40f, frame.MidY) }, 10, None));
            return Latest(moves, Initial) - Initial;
        }

        float wheel = Stepped(new InputEvent.Scroll(EditPhase.Step, SKPoint.Empty, new Vector2(0f, -120f)));
        float fingers = Stepped(new InputEvent.Scroll(EditPhase.Step, SKPoint.Empty, new Vector2(0f, 120f)) { IsDirectionInvertedFromDevice = true });
        Assert.NotEqual(0f, wheel);
        Assert.Equal(wheel, fingers, 3);
    }

    // --- [GESTURES]

    [Fact]
    public void PartNavigateTraceAndSelectRespondToPointerGesturesThroughMount() {
        using Shaping shaping = new();
        Key viewport = new Key.Named("viewport");
        PlotPlane rest = new PlotPlane.Cartesian(new Axis.Linear(new AxisRange(0f, 100f)), new Axis.Linear(new AxisRange(0f, 100f)));
        Atom<Seq<Edit<PlotPlane>>> pans = Atom(Seq<Edit<PlotPlane>>());
        Func<View> navigating = () => new View.Plotted(Latest(pans, rest), new Pinned(Vector2.Zero, new View.Layers())) {
            Key = viewport,
            BoxSizing = new BoxSizing(Fixed(200f), Fixed(200f)),
            Behavior = Behavior.None with {
                Part = new Part.Navigate(new Bound<PlotPlane>(new Key.Named("view"), "View", Some(Latest(pans, rest)), Observe(pans)) { Default = Some(rest), Settable = true }),
            },
            Spoken = Accessible.Derived with { Role = AccessRole.Group },
        };

        Mount vpMount = Mounted(shaping, navigating());
        SKRect vpFrame = Framed(vpMount, viewport);
        SKPoint center = new(vpFrame.MidX, vpFrame.MidY);
        SKPoint aside = new(vpFrame.MidX + 40f, vpFrame.MidY);
        Mount panned = Send(vpMount, (Pointer(EditPhase.Begin, center), 10, None),
            (Pointer(EditPhase.Preview, aside), 20, Some(navigating)), (Pointer(EditPhase.Commit, aside), 30, Some(navigating)));
        Assert.NotEqual(rest, Latest(pans, rest));

        _ = Send(panned, (Pointer(EditPhase.Begin, center, clicks: 2), 40, None), (Pointer(EditPhase.Commit, center, clicks: 2), 50, Some(navigating)));
        Assert.Equal(rest, Latest(pans, rest));

        Key trace = new Key.Named("trace");
        Atom<Seq<(Seq<StrokePoint> Points, EditPhase Phase)>> traces = Atom(Seq<(Seq<StrokePoint> Points, EditPhase Phase)>());
        Func<(Seq<StrokePoint> Points, EditPhase Phase), IO<Unit>> traced = Observe(traces);
        View traceView = new View.Plotted(rest, new Pinned(Vector2.Zero, new View.Layers())) {
            Key = trace,
            BoxSizing = new BoxSizing(Fixed(200f), Fixed(200f)),
            Behavior = Behavior.None with { Part = new Part.Trace((points, phase) => traced((points, phase))) { Closed = true } },
            Spoken = Accessible.Derived with { Role = AccessRole.Group },
        };
        Mount traceMount = Mounted(shaping, traceView);
        SKRect traceFrame = Framed(traceMount, trace);
        _ = Send(traceMount,
            (Pointer(EditPhase.Begin, new SKPoint(traceFrame.Left + 20f, traceFrame.Top + 20f)), 10, None),
            (Pointer(EditPhase.Preview, new SKPoint(traceFrame.Left + 100f, traceFrame.Top + 20f)), 20, None),
            (Pointer(EditPhase.Preview, new SKPoint(traceFrame.MidX, traceFrame.MidY)), 30, None),
            (Pointer(EditPhase.Commit, new SKPoint(traceFrame.MidX, traceFrame.MidY)), 40, None));
        Seq<StrokePoint> stroke = traces.Value.Last.Map(static held => held.Points).IfNone([]);
        Assert.True(stroke.Count >= 4);
        Assert.Equal(stroke.Head, stroke.Last);

        Key text = new Key.Named("text");
        TextSelection initial = new("Hello World", 0, 0);
        Atom<Seq<Edit<TextSelection>>> selected = Atom(Seq<Edit<TextSelection>>());
        Func<View> selecting = () => new View.Text("Hello World") {
            Key = text,
            Behavior = Behavior.None with {
                Part = new Part.Select(new Bound<TextSelection>(new Key.Named("selection"), "Selection", Some(Latest(selected, initial)), Observe(selected)) { Settable = true }),
            },
            Spoken = Accessible.Derived with { Role = AccessRole.Text },
        };
        Mount textMount = Mounted(shaping, selecting());
        SKRect textFrame = Framed(textMount, text);
        SKPoint word = new(textFrame.Left + 10f, textFrame.Top + 6f);
        Mount selectedWord = Send(textMount, (Pointer(EditPhase.Begin, word, clicks: 2), 10, None), (Pointer(EditPhase.Commit, word, clicks: 2), 20, Some(selecting)));
        Assert.Equal(new TextSelection("Hello World", 0, 6), Latest(selected, initial));

        _ = Send(selectedWord, (new InputEvent.Perform(Act.SelectAll, new Target.Focused()), 30, Some(selecting)));
        Assert.Equal(new TextSelection("Hello World", 0, 11), Latest(selected, initial));
    }

    // --- [UNIT_VALUES]

    [Fact]
    public void RectMovedSupportsAllNineAnchorsAndAspectLock() {
        UnitRect initial = new(new UnitPoint(Fraction.Clamped(0.2f), Fraction.Clamped(0.2f)), new UnitPoint(Fraction.Clamped(0.6f), Fraction.Clamped(0.6f)));

        UnitRect translated = Grips.Rect(None).Moved(initial, [new Grip(new Key.Ordinal(4u), new Vector2(0.95f, 0.95f))], KeyModifiers.None).Value;
        Assert.Equal(0.4f, Width(translated), 3);
        Assert.Equal(0.4f, Height(translated), 3);
        Assert.Equal(1f, (float)translated.High.X, 3);
        Assert.Equal(1f, (float)translated.High.Y, 3);

        UnitRect locked = Grips.Rect(Factor.Validated(2f).ToOption()).Moved(initial, [new Grip(new Key.Ordinal(8u), new Vector2(0.8f, 0.5f))], KeyModifiers.None).Value;
        Assert.Equal(0.6f, Width(locked), 3);
        Assert.Equal(0.3f, Height(locked), 3);
        Assert.Equal(2f, Width(locked) / Height(locked), 3);

        UnitRect topEdge = Grips.Rect(Factor.Validated(2f).ToOption()).Moved(initial, [new Grip(new Key.Ordinal(1u), new Vector2(0.5f, 0.3f))], KeyModifiers.None).Value;
        Assert.Equal(0.3f, Height(topEdge), 3);
        Assert.Equal(0.6f, Width(topEdge), 3);
    }

    // --- [PRESSES]

    [Fact]
    public void TogglingASelectionRestoresReselectedKeysAtTheEndOfTouchOrder()
        => Gen.Int[0, 6].Array[1, 48].Sample(static touches => {
            Seq<Key> keys = toSeq(Enumerable.Range(0, 7)).Map(Key (index) => new Key.Ordinal((uint)index));
            ImmutableList<int> model = touches.Aggregate(ImmutableList<int>.Empty,
                static (chosen, index) => chosen.Contains(index) ? chosen.Remove(index) : chosen.Add(index));
            Selection actual = touches.Aggregate(Selection.Unselected,
                (selection, index) => selection.Pressed(keys, keys[index], KeyModifiers.Primary, clicked: true));

            Assert.Equal<Key>(model.Select(index => keys[index]), Assert.IsType<Selection.Many>(actual).Chosen);
        });

    [Fact]
    public void PressingInsideAnExtendedSelectionMovesFocusWithoutLosingTheDragGroup() {
        Seq<Key> keys = [new Key.Named("four"), new Key.Named("one"), new Key.Named("three"), new Key.Named("two")];
        Selection.Many held = new([keys[3], keys[1]]);
        Assert.Equal(Some(keys[1]), held.Lead);
        Selection span = held.Pressed(keys, keys[1], KeyModifiers.None, clicked: true)
            .Pressed(keys, keys[3], KeyModifiers.Shift, clicked: true)
            .Pressed(keys, keys[2], KeyModifiers.None, clicked: false);

        Assert.Equal<Key>(keys.Skip(1), Assert.IsType<Selection.Many>(span).Chosen);
        Assert.Equal(Some(keys[2]), span.Lead);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public void ATemporaryPressReleasesExactlyOnceOnCancelOrReleaseOutside(bool cancel) {
        using Shaping shaping = new();
        Key key = new Key.Named("temporary");
        Atom<Seq<bool>> events = Atom(Seq<bool>());
        Part.Press press = new(static _ => unitIO) { Held = Some(Observe(events)) };
        View face = new View.Layers {
            Key = key,
            Behavior = Behavior.None with { Part = press },
            BoxSizing = new BoxSizing(Fixed(80f), Fixed(32f)),
            Spoken = Accessible.Derived with { Role = AccessRole.Button },
        };
        Mount mount = Mounted(shaping, face);
        SKRect frame = Framed(mount, key);
        SKPoint at = new(frame.MidX, frame.MidY);
        Mount down = Send(mount, (Pointer(EditPhase.Begin, at), 10, None));
        Assert.Equal<bool>([true], events.Value);
        _ = Send(down,
            (Pointer(cancel ? EditPhase.Cancel : EditPhase.Commit, new SKPoint(310f, 240f)), 20, None),
            (Pointer(EditPhase.Commit, at), 30, None));

        Assert.Equal<bool>([true, false], events.Value);
    }

    [Fact]
    public void ADoubleClickActivatesTheHitItemWithoutRepeatingItsOrdinaryPress() {
        using Shaping shaping = new();
        Key key = new Key.Named("open");
        Atom<Seq<int>> clicks = Atom(Seq<int>());
        Part.Press press = new(_ => Observe(clicks)(1)) { Activated = Some<Func<SKRect, IO<Unit>>>(_ => Observe(clicks)(2)) };
        Mount mount = Mounted(shaping, new View.Layers {
            Key = key,
            Behavior = Behavior.None with { Part = press },
            BoxSizing = new BoxSizing(Fixed(80f), Fixed(32f)),
            Spoken = Accessible.Derived with { Role = AccessRole.Button },
        });
        SKRect frame = Framed(mount, key);
        SKPoint at = new(frame.MidX, frame.MidY);
        _ = Send(mount, (Pointer(EditPhase.Begin, at), 1, None), (Pointer(EditPhase.Commit, at), 2, None),
            (Pointer(EditPhase.Begin, at, 2), 3, None), (Pointer(EditPhase.Commit, at, 2), 4, None));

        Assert.Equal<int>([1, 2], clicks.Value);
    }


    [Fact]
    public void SelectionEnclosedIgnoresStrayKeysAbsentFromOrderedItems() {
        Seq<Key> ordered = [new Key.Named("a"), new Key.Named("b"), new Key.Named("c")];
        Key stray = new Key.Named("ghost");
        HashSet<Key> covered = [ordered[1], stray];

        Selection.Many plain = Assert.IsType<Selection.Many>(Selection.Unselected.Enclosed(ordered, covered, KeyModifiers.None));
        Assert.Equal<Key>([ordered[1]], plain.Chosen);
        Assert.False(plain.Holds(stray));

        Selection.Many added = Assert.IsType<Selection.Many>(new Selection.Many([ordered[0]]).Enclosed(ordered, covered, KeyModifiers.Shift));
        Assert.Equal<Key>([ordered[0], ordered[1]], added.Chosen);
        Assert.False(added.Holds(stray));

        Selection.Many toggled = Assert.IsType<Selection.Many>(new Selection.Many([ordered[1]]).Enclosed(ordered, covered, KeyModifiers.Primary));
        Assert.Empty(toggled.Chosen);
        Assert.False(toggled.Holds(stray));
    }

    // --- [TRACKING]

    [Fact]
    public async Task TrackingEmitsBeginPreviewCommitAndCancelsOnReturnAndAbort() {
        Atom<Seq<(EditPhase Phase, Option<int> Value)>> log = Atom(Seq<(EditPhase Phase, Option<int> Value)>());
        Tracking<int> tracking = new(
            10,
            [Receiver<int>.Of(static x => x, edit => IO.lift(() => {
                log.Swap(prior => prior.Add((edit.Phase, edit.Value)));
                return unit;
            }), 10)],
            CursorShape.Grab) {
            Step = static (start, gesture) => gesture is Gesture.Press press ? Some(start + (int)(press.At.X - press.From.X)) : None,
        };

        Reply began = tracking.Began(new Gesture.Press(SKPoint.Empty, None, PointerButton.Primary, 1)).IfNone(static () => throw new InvalidOperationException());
        Assert.Empty(began.Effects);

        Track track1 = began.Track.IfNone(static () => throw new InvalidOperationException());
        Reply moved1 = track1.Moved(new Gesture.Press(SKPoint.Empty, Some(new SKPoint(5f, 0f)), PointerButton.Primary, 1));
        Track track2 = moved1.Track.IfNone(static () => throw new InvalidOperationException());
        Assert.Equal(CursorShape.Grabbing, track2.Cursor);

        Reply moved2 = track2.Moved(new Gesture.Press(SKPoint.Empty, Some(new SKPoint(8f, 0f)), PointerButton.Primary, 1));
        Track track3 = moved2.Track.IfNone(static () => throw new InvalidOperationException());

        Seq<IO<Unit>> committed = track3.Released(new Gesture.Press(SKPoint.Empty, Some(new SKPoint(8f, 0f)), PointerButton.Primary, 1) { Ended = true });
        await RunEffectsAsync(moved1.Effects + moved2.Effects + committed);

        Assert.Equal([(EditPhase.Begin, Some(15)), (EditPhase.Preview, Some(18)), (EditPhase.Commit, Some(18))], log.Value);

        log.Swap(static _ => []);
        await RunEffectsAsync(track3.Released(new Gesture.Press(SKPoint.Empty, Some(SKPoint.Empty), PointerButton.Primary, 1) { Ended = true }));
        Assert.Equal([(EditPhase.Cancel, Some(10))], log.Value);

        log.Swap(static _ => []);
        await RunEffectsAsync(track3.Cancelled());
        Assert.Equal([(EditPhase.Cancel, Some(10))], log.Value);
    }

    private static async Task RunEffectsAsync(Seq<IO<Unit>> effects) => _ = await effects.MapM(identity).RunAsync(TestContext.Current.CancellationToken);

    // --- [PLACEMENT]

    [Fact]
    public void AtSplitsUnitIntervalIntoTwoOrThreeBands()
        => Assert.All(Seq<(float Value, bool Nests, Placement Expected)>(
            (0.0f, false, Placement.Before),
            (0.49f, false, Placement.Before),
            (0.50f, false, Placement.After),
            (1.0f, false, Placement.After),
            (0.0f, true, Placement.Before),
            (0.32f, true, Placement.Before),
            (0.50f, true, Placement.Inside),
            (0.68f, true, Placement.After),
            (1.0f, true, Placement.After)),
            static row => Assert.Equal(row.Expected, Placement.At(Fraction.Validated(row.Value).ThrowIfFail(), row.Nests)));
}
