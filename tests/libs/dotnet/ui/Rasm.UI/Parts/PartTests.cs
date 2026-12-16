using System.Numerics;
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
}
