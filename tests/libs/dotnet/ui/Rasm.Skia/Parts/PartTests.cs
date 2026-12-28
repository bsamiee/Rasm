using System.Numerics;
using CsCheck;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Hosting;
using Rasm.Skia.Input;
using Rasm.Skia.Layout;
using Rasm.Skia.Mounting;
using Rasm.Skia.Parts;
using Rasm.Skia.Plotting;
using Rasm.Skia.Tests.Rendering;
using Rasm.Testing;
using SkiaSharp;
using Xunit;
using static Rasm.Skia.Tests.Rendering.RasterFixture;
using static Rasm.Testing.DrawnViews;

namespace Rasm.Skia.Tests.Parts;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class PartTests(RasterFixture ui) {

    // --- [SELECTION]

    [Fact]
    public void TogglingASelectionRestoresReselectedKeysAtTheEndOfTouchOrder()
        => Gen.Int[0, 6].Array[1, 48].Sample(static touches => {
            Seq<Key> keys = toSeq(Enumerable.Range(0, 7)).Map(Key (index) => new Key.Ordinal((uint)index));
            int[] model = [.. touches.Select(static (item, at) => (item, at))
                .GroupBy(static hit => hit.item)
                .Where(static hits => int.IsOddInteger(hits.Count()))
                .OrderBy(static hits => hits.Last().at)
                .Select(static hits => hits.Key)];
            Selection actual = touches.Aggregate(Selection.Unselected,
                (selection, index) => selection.Pressed(keys, keys[index], KeyModifiers.Primary, clicked: true));

            Assert.Equal(model.Select(index => keys[index]), Assert.IsType<Selection.Many>(actual).Chosen);
        });

    [Fact]
    public void PressingInsideAnExtendedSelectionMovesFocusWithoutLosingTheDragGroup() {
        Seq<Key> keys = [new Key.Named("four"), new Key.Named("one"), new Key.Named("three"), new Key.Named("two")];
        Selection.Many held = new([keys[3], keys[1]]);
        Selection span = held.Pressed(keys, keys[1], KeyModifiers.None, clicked: true)
            .Pressed(keys, keys[3], KeyModifiers.Shift, clicked: true)
            .Pressed(keys, keys[2], KeyModifiers.None, clicked: false);

        Assert.Equal<Key>(keys.Skip(1), Assert.IsType<Selection.Many>(span).Chosen);
        Assert.Equal(Some(keys[1]), Assert.IsType<Selection.Many>(span).Anchor);
        Assert.Equal(Some(keys[2]), span.Lead);
    }

    public static TheoryData<KeyModifiers, uint[], uint[]> Enclosures
        => new() {
            { KeyModifiers.None, [0u], [1u] },
            { KeyModifiers.Shift, [0u], [0u, 1u] },
            { KeyModifiers.Primary, [1u], [] },
        };

    [Theory]
    [MemberData(nameof(Enclosures), DisableDiscoveryEnumeration = true)]
    public void AStaleMarqueeKeyNeverEntersTheSelection(KeyModifiers modifiers, uint[] alreadyChosen, uint[] expected) {
        Seq<Key> ordered = [new Key.Ordinal(0u), new Key.Ordinal(1u), new Key.Ordinal(2u)];
        Selection.Many original = new([.. alreadyChosen.Select(index => ordered[(int)index])]);
        Selection.Many selected = Assert.IsType<Selection.Many>(
            original.Enclosed(ordered, [ordered[1], new Key.Ordinal(3u)], modifiers));

        Assert.Equal(expected.Select(index => ordered[(int)index]), selected.Chosen);
    }

    // --- [DRAGGING]

    [Fact]
    public void InvertedScrollingKeepsTheDragMovingInTheDeviceDirection() {
        const float Initial = 20f;
        Key track = new Key.Named("track");
        PlotPlane.Track plane = new(PhysicalAxis.Horizontal, new Axis.Linear(AxisRange.Validated(0f, 100f).ThrowIfFail()));
        float Stepped(InputEvent.Scroll scroll) {
            Atom<Seq<Edit<float>>> moves = Atom(Seq<Edit<float>>());
            Mount mount = ui.Open(new View.Flex(PhysicalAxis.Vertical,
                new Part.Drag<float>(new Bound<float>(new Key.Named("value"), "Value", Some(Initial), Observe(moves)) { Settable = true },
                    Grips.Along(plane, Lens.identity<float>())).Drawn(plane, new View.Layers()) with {
                    Key = track,
                    BoxSizing = new BoxSizing(Fixed(200f), Fixed(40f)),
                    Spoken = Accessible.Derived with { Role = AccessRole.Group },
                }), new SKSize(400f, 300f));
            SKRect frame = Framed(mount, track);
            _ = Dispatch(mount, (scroll with { At = new SKPoint(frame.Left + 40f, frame.MidY) }, 10, None));
            return Latest(moves, Initial) - Initial;
        }

        float wheel = Stepped(new InputEvent.Scroll(EditPhase.Step, SKPoint.Empty, new Vector2(0f, -120f)));
        float fingers = Stepped(new InputEvent.Scroll(EditPhase.Step, SKPoint.Empty, new Vector2(0f, 120f)) { IsDirectionInvertedFromDevice = true });
        Assert.NotEqual(0f, wheel);
        Assert.Equal(wheel, fingers, 3);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void LeavingADragAtItsOriginOrCancellingRestoresTheOriginalValue(bool cancel) {
        const float Original = 30f;
        Key key = new Key.Ordinal(0u);
        Atom<Seq<Edit<float>>> edits = Atom(Seq<Edit<float>>());
        PlotPlane.Track track = new(PhysicalAxis.Horizontal, new Axis.Linear(AxisRange.Validated(0f, 100f).ThrowIfFail()));
        Bound<float> value = new(key, nameof(value), Some(Original), Observe(edits)) { Settable = true };
        View face = new Part.Drag<float>(value, Grips.Along(track, Lens.identity<float>())).Drawn(track, new View.Layers()) with {
            Key = new Key.Named(nameof(track)),
            BoxSizing = new(Fixed(200f), Fixed(36f)),
            Spoken = Accessible.Derived with { Role = AccessRole.Group },
        };
        Mount start = ui.Open(new View.Flex(PhysicalAxis.Vertical, face), new SKSize(400f, 300f));
        SKRect frame = Framed(start, new Key.Named(nameof(track)));
        SKPoint origin = new(frame.Left + frame.Width * 0.3f, frame.MidY);
        SKPoint first = new(frame.Left + frame.Width * 0.5f, frame.MidY);
        SKPoint second = new(frame.Left + frame.Width * 0.75f, frame.MidY);
        _ = Dispatch(start,
            (Pointer(EditPhase.Begin, origin), 1, None),
            (Pointer(EditPhase.Preview, first), 10, None),
            (Pointer(EditPhase.Preview, second), 20, None),
            (Pointer(cancel ? EditPhase.Cancel : EditPhase.Commit, cancel ? second : origin), 30, None),
            (Pointer(EditPhase.Commit, first), 40, None));

        Assert.Equal<EditPhase>([EditPhase.Begin, EditPhase.Preview, EditPhase.Cancel], edits.Value.Map(static edit => edit.Phase));
        Expect.Close([50f, 75f, Original], edits.Value.Map(static edit => edit.Change(Original).ThrowIfFail()).ToArray(), 1e-3f);
    }

    public static TheoryData<InputAction, float> Ends
        => new() {
            { InputAction.Top, 100f },
            { InputAction.Bottom, 0f },
        };

    [Theory]
    [MemberData(nameof(Ends), DisableDiscoveryEnumeration = true)]
    public void TopAndBottomMoveAnUprightSliderToTheEndDrawnOnThatSide(InputAction act, float expected) {
        const float Initial = 30f;
        Key slider = new Key.Named(nameof(slider));
        Atom<Seq<Edit<float>>> edits = Atom(Seq<Edit<float>>());
        PlotPlane.Track track = new(PhysicalAxis.Vertical, new Axis.Linear(AxisRange.Validated(0f, 100f).ThrowIfFail()));
        Bound<float> value = new(slider, nameof(value), Some(Initial), Observe(edits)) { Settable = true };
        View face = new Part.Drag<float>(value, Grips.Along(track, Lens.identity<float>())).Drawn(track, new View.Layers()) with {
            Key = slider,
            BoxSizing = new(Fixed(36f), Fixed(200f)),
            Spoken = Accessible.Derived with { Role = AccessRole.Group },
        };
        Mount start = ui.Open(new View.Flex(PhysicalAxis.Horizontal, face), new SKSize(400f, 300f));
        AccessibilityNode grip = Assert.Single(start.Spoken[RasterFixture.Pane].Flattened, static node => node.Role == AccessRole.Slider);

        _ = Dispatch(start, (new InputEvent.Perform(act, new EventTarget.Element(grip.Key)), 1, None));

        Assert.Equal(expected, Latest(edits, Initial), 1e-3f);
    }

    public static TheoryData<float, KeyModifiers, float, Option<DetentKind>> Stops
        => new() {
            { 101f, KeyModifiers.None, 50f, Some(DetentKind.Alignment) },
            { 199f, KeyModifiers.None, 100f, Some(DetentKind.Limit) },
            { 1f, KeyModifiers.None, 0f, Some(DetentKind.Limit) },
            { 101f, KeyModifiers.Option, 50.5f, None },
            { 199f, KeyModifiers.Option, 99.5f, None },
        };

    [Theory]
    [MemberData(nameof(Stops), DisableDiscoveryEnumeration = true)]
    public void ADragAnnouncesTheKindOfStopOnceUnlessOptionBypassesIt(float offset, KeyModifiers modifiers, float expected, Option<DetentKind> kind) {
        Key slider = new Key.Named(nameof(slider));
        Atom<Seq<Edit<float>>> edits = Atom(Seq<Edit<float>>());
        PlotPlane.Track track = new(PhysicalAxis.Horizontal, new Axis.Linear(AxisRange.Validated(0f, 100f).ThrowIfFail()));
        Bound<float> value = new(slider, nameof(value), Some(20f), Observe(edits)) { Settable = true };
        View face = new Part.Drag<float>(value, Grips.Along(track, Lens.identity<float>())) {
            Fine = Factor.Unit,
            Detents = [new(0f, 0.5f), new(50f, 0.5f), new(100f, 0.5f)],
        }
            .Drawn(track, new View.Layers()) with {
            Key = slider,
            BoxSizing = new(Fixed(200f), Fixed(36f)),
            Spoken = Accessible.Derived with { Role = AccessRole.Group },
        };
        Mount start = ui.Open(new View.Flex(PhysicalAxis.Vertical, face), new SKSize(400f, 300f));
        SKRect frame = Framed(start, slider);
        Mount down = Dispatch(start, (Pointer(EditPhase.Begin, new SKPoint(frame.Left + 40f, frame.MidY)) with { Modifiers = modifiers }, 1, None));
        InputEvent.Pointer target = Pointer(EditPhase.Preview, new SKPoint(frame.Left + offset, frame.MidY)) with { Modifiers = modifiers };

        (Mount moved, Dispatch first) = down.Receive(RasterFixture.Pane, target, NodaTime.Duration.FromMilliseconds(10));
        Dispatch repeated = moved.Receive(RasterFixture.Pane, target, NodaTime.Duration.FromMilliseconds(20)).Dispatch;

        Assert.Equal(kind.ToSeq(), first.Changes.OfType<PaneChange.Spoken>().SelectMany(static change => change.Notices)
            .OfType<AccessibilityNotice.Detent>().Select(static notice => notice.Kind));
        Assert.Empty(repeated.Changes.OfType<PaneChange.Spoken>().SelectMany(static change => change.Notices).OfType<AccessibilityNotice.Detent>());
        first.Effects.Iter(static effect => effect.Run());
        Assert.Equal(expected, Assert.Single(edits.Value).Change(20f).ThrowIfFail(), 1e-3f);
    }

    [Fact]
    public void AClosedTraceClosesOnlyOnReleaseAndKeepsTheVerticesInPointerOrder() {
        Atom<Seq<(Seq<StrokePoint> Trail, EditPhase Phase)>> strokes = Atom(Seq<(Seq<StrokePoint>, EditPhase)>());
        Key key = new Key.Named(nameof(strokes));
        Func<(Seq<StrokePoint>, EditPhase), IO<Unit>> record = Observe(strokes);
        View plotted = new View.Plotted(PlotPlane.Cartesian.Unit, new Pinned(Vector2.Zero, new View.Layers())) {
            Key = key,
            BoxSizing = new(Fixed(200f), Fixed(200f)),
            Behavior = Behavior.None with { Part = new Part.Trace((points, phase) => record((points, phase))) { Closed = true } },
            Spoken = Accessible.Derived with { Role = AccessRole.Group },
        };
        Mount start = ui.Open(new View.Flex(PhysicalAxis.Vertical, plotted), new SKSize(400f, 300f));
        SKRect frame = Framed(start, key);
        SKPoint first = new(frame.Left + 40f, frame.Top + 40f);
        SKPoint second = new(frame.Left + 160f, frame.Top + 40f);
        SKPoint third = new(frame.Left + 160f, frame.Top + 140f);
        SKPoint last = new(frame.Left + 40f, frame.Top + 140f);
        Mount moving = Dispatch(start, (Pointer(EditPhase.Begin, first), 1, None), (Pointer(EditPhase.Preview, second), 2, None),
            (Pointer(EditPhase.Preview, third), 3, None));

        Seq<StrokePoint> preview = strokes.Value.Last.IfNone(() => throw Xunit.Sdk.FailException.ForFailure("The stroke produced no preview.")).Trail;
        Assert.NotEqual(preview.Head, preview.Last);
        _ = Dispatch(moving, (Pointer(EditPhase.Commit, last), 4, None));

        Seq<StrokePoint> committed = Assert.Single(strokes.Value, static stroke => stroke.Phase == EditPhase.Commit).Trail;
        SKPoint[] vertices = [first, second, third, last, first];
        Assert.Equal(vertices.Length, committed.Count);
        Assert.All(vertices, (point, index) => {
            Vector2 at = committed[index].At;
            Assert.Equal(point.X, frame.Left + at.X * frame.Width, 1e-3f);
            Assert.Equal(point.Y, frame.Bottom - at.Y * frame.Height, 1e-3f);
        });
    }

    // --- [PRESSES]

    public static TheoryData<EditPhase, bool> Interruptions
        => new() {
            { EditPhase.Cancel, false },
            { EditPhase.Commit, true },
        };

    [Theory]
    [MemberData(nameof(Interruptions), DisableDiscoveryEnumeration = true)]
    public void AnInterruptedPressReleasesItsHoldOnceWithoutInvokingTheButton(EditPhase end, bool outside) {
        Key button = new Key.Ordinal(1u);
        Atom<Seq<bool>> held = Atom(Seq<bool>());
        Atom<Seq<SKRect>> invoked = Atom(Seq<SKRect>());
        Part.Press press = new(Observe(invoked)) { Held = Some(Observe(held)) };
        View face = new View.Layers {
            Key = button,
            Behavior = Behavior.None with { Part = press },
            BoxSizing = new(Fixed(80f), Fixed(32f)),
            Spoken = Accessible.Derived with { Role = AccessRole.Button },
        };
        Mount start = ui.Open(new View.Layers(face), new SKSize(400f, 300f));
        SKRect frame = Framed(start, button);
        SKPoint at = new(frame.MidX, frame.MidY);
        Mount down = Dispatch(start, (Pointer(EditPhase.Begin, at), 1, None));
        Assert.Equal<bool>([true], held.Value);

        Mount released = Dispatch(down, (Pointer(end, outside ? new SKPoint(frame.Right + 40f, frame.Bottom + 40f) : at), 2, None));
        Assert.True(released.Captured.IsNone);
        Assert.Equal<bool>([true, false], held.Value);
        _ = Dispatch(released, (Pointer(EditPhase.Commit, at), 3, None));
        Assert.Equal<bool>([true, false], held.Value);
        Assert.Empty(invoked.Value);
    }

    [Fact]
    public void TheSecondClickActivatesTheHitButtonWithoutRepeatingItsOrdinaryPress() {
        Key button = new Key.Ordinal(1u);
        Atom<Seq<SKRect>> presses = Atom(Seq<SKRect>());
        Atom<Seq<SKRect>> activations = Atom(Seq<SKRect>());
        Part.Press press = new(Observe(presses)) { Activated = Some(Observe(activations)) };
        View face = new View.Layers {
            Key = button,
            Behavior = Behavior.None with { Part = press },
            BoxSizing = new(Fixed(80f), Fixed(32f)),
            Spoken = Accessible.Derived with { Role = AccessRole.Button },
        };
        Mount start = ui.Open(new View.Layers(face), new SKSize(400f, 300f));
        SKRect frame = Framed(start, button);
        SKPoint at = new(frame.MidX, frame.MidY);
        Mount first = Dispatch(start, (Pointer(EditPhase.Begin, at), 1, None), (Pointer(EditPhase.Commit, at), 2, None));
        Assert.Equal(frame, Assert.Single(presses.Value));
        Assert.Empty(activations.Value);

        _ = Dispatch(first, (Pointer(EditPhase.Begin, at, 2), 3, None), (Pointer(EditPhase.Commit, at, 2), 4, None));

        Assert.Equal(frame, Assert.Single(activations.Value));
        Assert.Single(presses.Value);
    }

    // --- [GRIPS]

    [Fact]
    public void MovingAChartBrushHandleEditsTheBrushAndLeavesTheViewStill() {
        Atom<Seq<Edit<PlotPlane>>> viewEdits = Atom(Seq<Edit<PlotPlane>>());
        Atom<Seq<Edit<PlotPlane>>> brushEdits = Atom(Seq<Edit<PlotPlane>>());
        PlotPlane.Cartesian world = PlotPlane.Cartesian.Unit;
        PlotPlane.Cartesian brush = new(new Axis.Linear(AxisRange.Validated(0.25f, 0.75f).ThrowIfFail()), world.Y);
        Chart chart = new(new Series(new Key.Ordinal(0u), "Trend", new Figure.Path([Vector2.Zero, Vector2.One]))) {
            Plane = Some<PlotPlane>(world),
            Guides = Some(Seq<Guide>()),
            Navigation = Some(new Bound<PlotPlane>(new Key.Named(nameof(world)), nameof(world), Some<PlotPlane>(world), Observe(viewEdits)) { Settable = true }),
            Brush = Some(new Brush(new Bound<PlotPlane>(new Key.Named(nameof(brush)), nameof(brush), Some<PlotPlane>(brush), Observe(brushEdits)) { Settable = true })),
        };
        Mount mounted = ui.Open(new View.Layers(chart) { BoxSizing = new(Fixed(260f), Fixed(180f)) }, new SKSize(400f, 300f));
        Seq<AccessibilityNode> handles = mounted.Spoken[RasterFixture.Pane].Flattened.Filter(static node => node.Role == AccessRole.Handle);
        SKRect lower = Assert.Single(handles, static node => node.Spoken.Value.Exists(static value => value is AccessValue.Point { At: { X: 0.25f, Y: 0.5f } })).Frame;
        SKRect higher = Assert.Single(handles, static node => node.Spoken.Value.Exists(static value => value is AccessValue.Point { At: { X: 0.75f, Y: 0.5f } })).Frame;
        SKPoint origin = new(lower.MidX, lower.MidY);
        SKPoint target = new((lower.MidX + higher.MidX) / 2f, lower.MidY);
        _ = Dispatch(mounted, (Pointer(EditPhase.Begin, origin), 1, None), (Pointer(EditPhase.Preview, target), 10, None),
            (Pointer(EditPhase.Commit, target), 20, None));

        PlotPlane.Cartesian changed = Assert.IsType<PlotPlane.Cartesian>(
            Assert.Single(brushEdits.Value, static edit => edit.Phase == EditPhase.Commit).Change(brush).ThrowIfFail());
        Assert.Equal(0.5f, changed.X.Domain.From, 1e-3f);
        Assert.Equal(0.75f, changed.X.Domain.To);
        Assert.Equal(brush.Y, changed.Y);
        Assert.Empty(viewEdits.Value);
    }

    [Fact]
    public void TranslatingARectangleThroughTheFrameEdgePreservesItsSize() {
        UnitRect original = new(new UnitPoint(Fraction.Clamped(0.125f), Fraction.Clamped(0.25f)),
            new UnitPoint(Fraction.Clamped(0.625f), Fraction.Clamped(0.5f)));
        Grips<UnitRect> handles = Grips.Rect(None);
        Grip center = Assert.Single(handles.Read(original), static grip => grip.At == new Vector2(0.375f));

        UnitRect moved = handles.Moved(original, [center with { At = new(1f, 0f) }], KeyModifiers.None).Value;

        Assert.Equal(new UnitPoint(Fraction.Half, Fraction.MinValue), moved.Low);
        Assert.Equal(new UnitPoint(Fraction.MaxValue, Fraction.Clamped(0.25f)), moved.High);
    }

    [Fact]
    public void RemovingHandlesPreservesTheIdentityAndOrderOfEverySurvivor()
        => Gen.Int[0, 1].Array[1, 32].Sample(static deleted => {
            Seq<Vector2> points = toSeq(deleted.Select(static (_, index) => new Vector2(index, 0f)));
            Seq<Key> keys = toSeq(deleted.Select(static (_, index) => (Key)new Key.Ordinal((uint)index)));
            Seq<Key> removed = toSeq(keys.AsEnumerable().Where((_, index) => deleted[index] is 1));
            Grips<Seq<Vector2>> handles = Grips.Indexed(Lens.identity<Seq<Vector2>>());

            (Seq<Vector2> remaining, HashMap<Key, Option<Key>> renames) = Assert.Single(handles.Removed.Bind(remove => remove(points, removed.Rev())).ToSeq());

            Assert.Equal(points.AsEnumerable().Where((_, index) => deleted[index] is 0), remaining);
            Assert.All(keys, (key, index) => Assert.Equal(deleted[index] is 1 ? Option<Vector2>.None : Some(points[index]),
                renames[key].Map(next => remaining[(int)Assert.IsType<Key.Ordinal>(next).Index])));
        });

    // --- [NAVIGATION]

    [Theory]
    [InlineData(1f, 0.125f)]
    [InlineData(0.5625f, 0.1875f)]
    public void AnOverviewHandleStopsAtTheFirstLimitWithoutMovingTheOtherEnd(float maximum, float expected) {
        Atom<Seq<Edit<PlotPlane>>> edits = Atom(Seq<Edit<PlotPlane>>());
        PlotPlane.Cartesian world = PlotPlane.Cartesian.Unit;
        PlotPlane.Cartesian view = world with { X = new Axis.Linear(AxisRange.Validated(0.25f, 0.75f).ThrowIfFail()) };
        Part.Navigate navigation = new(new Bound<PlotPlane>(RasterFixture.Pane, nameof(view), Some<PlotPlane>(view), Observe(edits)) { Default = world, Settable = true }) {
            Bounds = Some<PlotPlane>(world with { X = new Axis.Linear(AxisRange.Validated(0.125f, 0.875f).ThrowIfFail()) }),
            Magnification = (0f, maximum),
            Free = HashSet(PhysicalAxis.Horizontal),
        };
        Mount start = ui.Open(navigation.Overview() with { BoxSizing = new(Fixed(256f), Fixed(128f)) }, new SKSize(400f, 300f));
        AccessibilityNode left = Assert.Single(start.Spoken[RasterFixture.Pane].Flattened,
            static node => node.Spoken.Value.Exists(static value => value is AccessValue.Point { At.X: 0.25f }));

        _ = Dispatch(start, (new InputEvent.Perform(InputAction.Home, new EventTarget.Element(left.Key)), 1, None));

        PlotPlane.Cartesian moved = Assert.IsType<PlotPlane.Cartesian>(Assert.Single(edits.Value).Change(view).ThrowIfFail());
        Assert.Equal((expected, 0.75f, view.Y), (moved.X.Domain.From, moved.X.Domain.To, moved.Y));
    }

    public static TheoryData<InputAction, float, float> ReversedEnds => new() { { InputAction.Top, 20f, 0f }, { InputAction.Bottom, 100f, 80f } };

    [Theory]
    [MemberData(nameof(ReversedEnds), DisableDiscoveryEnumeration = true)]
    public void AReversedAxisPansToItsVisualEnd(InputAction act, float from, float to) {
        Atom<Seq<Edit<PlotPlane>>> edits = Atom(Seq<Edit<PlotPlane>>());
        PlotPlane.Track view = new(PhysicalAxis.Vertical, new Axis.Linear(AxisRange.Validated(60f, 40f).ThrowIfFail()));
        Part.Navigate navigation = new(new Bound<PlotPlane>(RasterFixture.Pane, nameof(view), Some<PlotPlane>(view), Observe(edits)) { Settable = true }) {
            Bounds = Some<PlotPlane>(view with { Axis = new Axis.Linear(AxisRange.Validated(100f, 0f).ThrowIfFail()) }),
        };
        View plot = new View.Plotted(view) {
            BoxSizing = new(Fixed(40f), Fixed(200f)),
            Behavior = Behavior.None with { Part = navigation },
            Spoken = Accessible.Derived with { Role = AccessRole.Group },
        };
        Mount start = ui.Open(plot, new SKSize(400f, 300f));
        Key key = Assert.Single(start.Spoken[RasterFixture.Pane].Flattened).Key;

        _ = Dispatch(start, (new InputEvent.Perform(act, new EventTarget.Element(key)), 1, None));

        PlotPlane.Track moved = Assert.IsType<PlotPlane.Track>(Assert.Single(edits.Value).Change(view).ThrowIfFail());
        Assert.Equal((from, to), (moved.Axis.Domain.From, moved.Axis.Domain.To));
    }

    [Fact]
    public void ZoomingOutFromTheButtonKeepsTheViewInsideItsBounds() {
        Atom<Seq<Edit<PlotPlane>>> edits = Atom(Seq<Edit<PlotPlane>>());
        PlotPlane.Track view = new(PhysicalAxis.Horizontal, new Axis.Linear(AxisRange.Validated(0f, 5f).ThrowIfFail()));
        PlotPlane.Track bounds = new(PhysicalAxis.Horizontal, new Axis.Linear(AxisRange.Validated(0f, 10f).ThrowIfFail()));
        Part.Navigate navigate = new(new Bound<PlotPlane>(new Key.Named(nameof(view)), nameof(view), Some<PlotPlane>(view), Observe(edits)) { Settable = true }) {
            Bounds = Some<PlotPlane>(bounds),
            Notch = Factor.Validated(1.4f).ThrowIfFail(),
        };

        Assert.IsType<Part.Press>(navigate.Stepped(1)).Run(SKRect.Empty).Run();

        PlotPlane.Track zoomed = Assert.IsType<PlotPlane.Track>(Assert.Single(edits.Value).Change(view).ThrowIfFail());
        Assert.Equal(0f, zoomed.Axis.Domain.Low, 1e-4f);
        Assert.Equal(7f, zoomed.Axis.Domain.High, 1e-4f);
    }

    [Fact]
    public void ABoxDrawnWithOnlyTheHorizontalAxisFreeZoomsThatAxisToTheSelection() {
        Key plot = new Key.Named(nameof(plot));
        Atom<Seq<Edit<PlotPlane>>> edits = Atom(Seq<Edit<PlotPlane>>());
        PlotPlane.Cartesian unit = PlotPlane.Cartesian.Unit;
        Part.Navigate navigate = new(new Bound<PlotPlane>(plot, nameof(plot), Some<PlotPlane>(unit), Observe(edits)) { Settable = true }) {
            Boxed = true,
            Free = HashSet(PhysicalAxis.Horizontal),
        };
        View plotted = new View.Plotted(unit, new Pinned(Vector2.Zero, new View.Layers())) {
            Key = plot,
            BoxSizing = new(Fixed(200f), Fixed(200f)),
            Behavior = Behavior.None with { Part = navigate },
            Spoken = Accessible.Derived with { Role = AccessRole.Group },
        };
        Mount start = ui.Open(new View.Flex(PhysicalAxis.Vertical, plotted), new SKSize(400f, 300f));
        SKRect frame = Framed(start, plot);
        SKPoint corner = new(frame.Left + 0.25f * frame.Width, frame.Bottom - 0.3f * frame.Height);
        SKPoint opposite = new(frame.Left + 0.75f * frame.Width, frame.Bottom - 0.7f * frame.Height);

        _ = Dispatch(start, (Pointer(EditPhase.Begin, corner), 1, None), (Pointer(EditPhase.Preview, opposite), 10, None), (Pointer(EditPhase.Commit, opposite), 20, None));

        PlotPlane.Cartesian zoomed = Assert.IsType<PlotPlane.Cartesian>(Assert.Single(edits.Value, static edit => edit.Phase == EditPhase.Commit).Change(unit).ThrowIfFail());
        Assert.Equal(0.25f, zoomed.X.Domain.Low, 1e-4f);
        Assert.Equal(0.75f, zoomed.X.Domain.High, 1e-4f);
        Assert.Equal(unit.Y, zoomed.Y);
    }
}
