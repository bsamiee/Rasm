#if !WINDOWS
using System.Globalization;
using System.Runtime.Versioning;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.RhinoCommon.Bindings;
using Rasm.RhinoCommon.Events;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Hosts;
using Rasm.RhinoCommon.Widgets.Interactions;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Wacton.Unicolour;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Widgets;

// --- [TESTS] ---------------------------------------------------------------------------

[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
[SupportedOSPlatform("macos")]
public sealed class WidgetTests(Fixtures fixtures) {
    private sealed class SteppedClock(TimeSpan step) : TimeProvider {
        private long _ticks;

        public override long TimestampFrequency => TimeSpan.TicksPerSecond;

        public override long GetTimestamp() => Interlocked.Add(ref _ticks, step.Ticks);
    }

    private static WidgetSource<T>.State Overlaid<T>(RhinoDoc doc, StateSource<T> source) where T : notnull => new(source, new WidgetHost.Overlay { Document = Some(doc) });

    private static IO<(WidgetState<T> Initial, HostEvent<WidgetState<T>> Changed)> States<T>(WidgetSource<T>.State source, TimeProvider clock) where T : notnull
        => from current in atomIO(Option<WidgetState<T>>.None)
           from shown in new WidgetDefinition<T>(state => ignore(current.Swap(_ => Some(state))).Return(Widget.Empty)) { Clock = clock }.Show(source)
           select (Assert.Single(current.Value.ToSeq()), HostEvent.Of(current).Choose(static state => state));

    private static IO<BoundingBox> Bounds(RhinoDoc doc, WidgetPart part) => new WidgetDefinition<Unit>(_ => part).Show(doc, StateSource.Held(unit)).Bind(static shown => shown.Bounds);

    private static IO<WidgetState<(uint Id, int Value)>> UniqueItem(RhinoDoc doc, StateSource<Seq<(uint Id, int Value)>> source)
        => States(Overlaid(doc, source), TimeProvider.System).Map(static states =>
            Assert.Single(states.Initial.Each(identity, static (_, rows) => rows, static item => new Key.Ordinal(item.Id))));

    // --- [EDITS]

    [Fact]
    public async Task DeletingTheNativeWidgetDuringItsEditReleasesItWithoutRecreatingIt() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        TaskCompletionSource released = new(TaskCreationOptions.RunContinuationsAsynchronously);
        TaskCompletionSource<Point3d> changed = new(TaskCreationOptions.RunContinuationsAsynchronously);
        IO<Guid> drawn = IO.lift(() => Assert.Single(doc.Objects.GetObjectList(ObjectType.AnyObject)).Id);
        StateSource<Point3d> source = StateSource.Of(IO.pure(Point3d.Origin), Source.empty<Unit>(), commit =>
            from moved in IO.lift(() => commit.Change(Point3d.Origin))
            from noted in IO.lift(() => Assert.True(changed.TrySetResult(moved)))
            from id in drawn
            from deleted in IO.lift(() => Assert.True(doc.Objects.Delete(id, quiet: true)))
            select unit);
        await RhinoHost.RunAsync(RhinoHost.Native(
            from shown in new WidgetDefinition<Point3d>(static _ => new WidgetPart(new Primitive.Path(Point3d.Origin, new Point3d(2, 0, 0))))
                .Show(new WidgetSource<Point3d>.State(source, new WidgetHost.DocumentObject(doc, ("Test widget", "Test widgets"))) {
                    Responses = new ObjectResponses<Point3d> {
                        Transformed = Some<Func<Point3d, Transform, Fin<Point3d>>>(static (point, transform) => transform * point),
                        Removed = _ => IO.lift(() => ignore(released.TrySetResult())),
                    },
                })
            from id in drawn
            from edited in IO.lift(() => ignore(doc.Objects.Transform(id, Transform.Translation(3, 0, 0), deleteOriginal: true)))
            from retired in IO.liftAsync(environment => released.Task.WaitAsync(TimeSpan.FromSeconds(10), TimeProvider.System, environment.Token).ToUnit())
            from discarded in IO.liftVAsync(environment => shown.Bounds.RunSafeAsync(environment))
            from position in IO.liftAsync(environment => changed.Task.WaitAsync(environment.Token))
            from verified in IO.lift(() => {
                Assert.Equal(new Point3d(3, 0, 0), position);
                Assert.Empty(doc.Objects.GetObjectList(ObjectType.AnyObject));
                Expect.FailedReason(discarded, RhinoReason.Missing);
            }).OnMainThread
            select unit));
    }

    [Fact(Timeout = 30_000)]
    public async Task HoldingAFieldOnOneItemDoesNotHoldItsSiblingWithTheSameValue() {
        Property<int, int> field = new(new Key.Named(nameof(field)), nameof(field), static value => Some(value)) {
            Write = Some<Func<int, int, Fin<int>>>(static (_, next) => next),
        };
        Seq<bool> held = await RhinoHost.InDocumentAsync(fixtures, doc =>
            from states in States(Overlaid(doc, StateSource.Held(Seq(3, 3))), TimeProvider.System)
            let items = states.Initial.Each(identity, static (_, values) => values)
            from editing in RhinoHost.Observed(states.Changed.Choose(static state => Conversions.Present(state.Held, state)),
                items[1].Of(field).Write(EditPhase.Begin, 3))
            select editing.Each(identity, static (_, values) => values).Map(item => item.Holds(field)).Strict(), RhinoProcess.Bound()).WaitAsync(TestContext.Current.CancellationToken);
        Assert.Equal([false, true], held);
    }

    [Fact]
    public async Task AKeyedItemEditFollowsTheUniqueRowAfterReorderingAndCannotReplaceItsIdentity() {
        StateSource<Seq<(uint Id, int Value)>> source = StateSource.Held(Seq((1u, 3), (2u, 3), (1u, 7)));
        (Fin<Unit> refused, Seq<(uint Id, int Value)> values) = await RhinoHost.InDocumentAsync(fixtures, doc =>
            from row in UniqueItem(doc, source)
            let increase = row.Press(nameof(row.Value.Value), static item => (item.Id, item.Value + 1))
            let replace = row.Press(nameof(row.Value.Id), static item => (3u, item.Value))
            from reordered in source.Write(new(nameof(source), static rows => Seq((2u, 9), rows[0], rows[2])))
            from changed in increase.Ran([], Point3d.Origin)
            from attempted in replace.Ran([], Point3d.Origin).Try().Run().As()
            from current in source.Read
            select (attempted, Assert.Single(current)), RhinoProcess.Bound());

        Assert.Equal(new Key.Ordinal(2), Expect.FailedReason(refused, RhinoReason.Mismatched).Subject);
        Assert.Equal(Seq((2u, 10), (1u, 3), (1u, 7)), values);
    }

    [Fact]
    public async Task APressCannotChooseBetweenNewDuplicatesOrChangeAnItemAfterItsWidgetCloses() {
        Seq<(uint Id, int Value)> initial = [(1u, 3)];
        StateSource<Seq<(uint Id, int Value)>> source = StateSource.Held(initial);
        await RhinoHost.InDocumentAsync(fixtures, doc =>
            from press in (from row in UniqueItem(doc, source)
                           let edit = row.Press(nameof(row.Value.Value), static item => (item.Id, item.Value + 1)).Ran([], Point3d.Origin)
                           from changed in edit
                           from doubled in source.Write(new(nameof(source), static rows => rows.Add((1u, 7))))
                           from refused in edit.Try().Run().As()
                           from held in source.Read
                           from observed in IO.lift(() => {
                               Expect.FailedReason(refused, RhinoReason.Missing);
                               Assert.Equal(Seq((1u, 4), (1u, 7)), Assert.Single(held));
                           })
                           select edit).Bracket()
            from unique in source.Write(new(nameof(source), _ => initial))
            from stale in press
            from after in source.Read
            from unchanged in IO.lift(() => Assert.Equal(initial, Assert.Single(after)))
            select unit, RhinoProcess.Bound());
    }

    [Fact]
    public async Task EqualTargetsRefuseConflictingResultsBeforeEitherIsWritten() {
        StateSource<int> targets = StateSource.Merged(Seq(StateSource.Held(3), StateSource.Held(3)));
        Atom<int> next = Atom(3);
        (Fin<Unit> attempted, Seq<int> after) = await RhinoHost.InDocumentAsync(fixtures, doc =>
            from states in States(Overlaid(doc, targets), TimeProvider.System)
            let edit = states.Initial.Run(nameof(next), _ => next.SwapIO(static value => value + 1))
            from result in edit.Ran([], Point3d.Origin).Try().Run().As()
            from values in targets.Read
            select (result, values), RhinoProcess.Bound());
        Assert.Equal(nameof(next), Expect.FailedReason(attempted, RhinoReason.Repeated).Subject);
        Assert.Equal(Seq(3, 3), after);
    }

    // --- [BOUNDS]

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task ASectorBoundsItsWholeSweptArcAroundItsOverriddenOrigin(bool native) {
        Primitive.Sector arc = new(Plane.WorldXY, 2d, 0d, Math.PI) { Origin = Some<ScalarPoint>(new Point3d(5d, 0d, 0d)) };
        BoundingBox bounds = await RhinoHost.InDocumentAsync(fixtures, doc => Bounds(doc, new WidgetPart(arc)), native ? RhinoProcess.Native : RhinoProcess.Bound());

        RhinoHost.PointsClose(new Point3d(3d, 0d, 0d), bounds.Min, RhinoMath.SqrtEpsilon);
        RhinoHost.PointsClose(new Point3d(7d, 2d, 0d), bounds.Max, RhinoMath.SqrtEpsilon);
    }

    [Fact]
    public async Task OneFactorScalesBothPlanarAxesOfARotatedBoxAndLeavesItsHeightAlone() {
        Bound<double> factor = new(new Key.Named(nameof(factor)), nameof(factor), Some(2d), static _ => unitIO);

        BoundingBox bounds = await RhinoHost.InDocumentAsync(fixtures, doc =>
            use(static () => new BoundingBox(0d, 0d, 0d, 2d, 1d, 3d).ToBrep())
                .Bind(box => Bounds(doc, new WidgetPart(new Primitive.Geometry(box)) {
                    Frame = new PartFrame.Model(new Plane(Point3d.Origin, new Vector3d(3d, 4d, 0d), new Vector3d(-4d, 3d, 0d))),
                    Motions = [new PartMotion.Scale(factor, Plane.WorldXY, Axes.XY)],
                })), RhinoProcess.Bound());

        RhinoHost.PointsClose(new Point3d(-1.6d, 0d, 0d), bounds.Min, RhinoMath.SqrtEpsilon);
        RhinoHost.PointsClose(new Point3d(2.4d, 4.4d, 3d), bounds.Max, RhinoMath.SqrtEpsilon);
    }

    // --- [CLOCKS]

    [Theory]
    [InlineData(1)]
    [InlineData(90)]
    public async Task TheDefinitionClockDrivesTransitionTimeInPlaceOfTheSystemClock(int seconds) {
        NodaTime.Duration step = NodaTime.Duration.FromSeconds(seconds);
        Seq<NodaTime.Duration> times = await RhinoHost.InDocumentAsync(fixtures, doc =>
            from seen in atomIO(Seq<NodaTime.Duration>())
            from shown in new WidgetDefinition<Unit>(state => ignore(seen.Swap(held => held.Add(state.Transitions.Now))).Return(Widget.Empty)) {
                Clock = new SteppedClock(step.ToTimeSpan()),
            }.Show(Overlaid(doc, StateSource.Held(unit)))
            select seen.Value, RhinoProcess.Bound());

        Assert.NotEmpty(times);
        Assert.All(times, now => Assert.True(now >= step && now.ToInt128Nanoseconds() % step.ToInt128Nanoseconds() == 0,
            string.Create(CultureInfo.InvariantCulture, $"{now} is no whole count of {step}")));
    }

    [Fact]
    public async Task PlaybackTimeOverridesTheDefinitionClockAndKeyframesTransitions() {
        NodaTime.Duration played = NodaTime.Duration.FromMilliseconds(250);
        WidgetMotion shown = await RhinoHost.InDocumentAsync(fixtures, doc =>
            States(Overlaid(doc, StateSource.Held(unit)) with { Playback = IO.pure(Some(played)) }, new SteppedClock(TimeSpan.FromHours(1)))
                .Map(static states => states.Initial.Transitions), RhinoProcess.Bound());

        Assert.Equal((played, true), (shown.Now, shown.Keyframed));
    }

    // --- [HOST]

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task OutputDecidesWhetherAWidgetShowsInViewCapturesAndPrints(bool output) {
        Unicolour marker = new(ColourSpace.Rgb, 1d, 0d, 1d);
        Seq<bool> drawn = await RhinoHost.InDocumentAsync(fixtures, doc =>
            from view in Calls.Of(() => doc.Views.ActiveView)
            from framed in IO.lift(() => view.ActiveViewport.ZoomBoundingBox(new BoundingBox(-10d, -10d, -10d, 10d, 10d, 10d)))
            from shown in new WidgetDefinition<Unit>(_ => new Widget(new WidgetPart(new Primitive.Path(new Point3d(-10d, 0d, 0d), new Point3d(10d, 0d, 0d))) {
                Role = WidgetRole.Line,
                Style = new WidgetStyle { Stroke = Some<WidgetPaint>(marker), Width = Some<Scalar>(12d), Halo = None },
            }) { Output = output })
                .Show(doc, StateSource.Held(unit))
            from redrawn in IO.lift(view.Redraw)
            from settings in use(() => new ViewCaptureSettings(view, view.ActiveViewport.Size, 72d))
            from captures in IO.lift(() => Seq(
                new ViewCapture { Width = view.ActiveViewport.Size.Width, Height = view.ActiveViewport.Size.Height }.CaptureToBitmap(view),
                ViewCapture.CaptureToBitmap(settings)))
            select captures.Map(bitmap => {
                using System.Drawing.Bitmap held = Assert.IsType<System.Drawing.Bitmap>(bitmap);
                int middle = held.Height / 2;
                return toSeq(Enumerable.Range(0, held.Width))
                    .Exists(x => toSeq(Enumerable.Range(middle - 8, 17)).Exists(y => held.GetPixel(x, y) is { R: > 200, G: < 60, B: > 200 }));
            }).Strict(), RhinoProcess.Native);
        Assert.Equal(Seq(output, output), drawn);
    }

    [Fact]
    public async Task APromptOutsideACommandReservesPrintableKeysWithoutClaimingOverlayFocus() {
        (rhino_input_state_flags before, rhino_input_state_flags during) = await RhinoHost.InDocumentAsync(fixtures, static doc =>
            from idle in InputState(doc)
            from prompted in (from prior in Scopes.Acquired(IO.lift(static () => RhinoApp.CommandPrompt), static prior => IO.lift(() => RhinoApp.SetCommandPromptMessage(prior)))
                              from set in IO.lift(static () => RhinoApp.SetCommandPrompt("Pick a focus distance"))
                              from read in InputState(doc)
                              select read).Bracket()
            select (idle, prompted), RhinoProcess.Native);

        Assert.Equal((rhino_input_state_flags.none, rhino_input_state_flags.prompt_active), (before, during));
    }

    private static unsafe IO<rhino_input_state_flags> InputState(RhinoDoc doc)
        => IO.lift(() => Native.Value<rhino_input_state>(doc, state => NativeMethods.rhino_input_state_read(doc.RuntimeSerialNumber, state)).Map(static state => state.flags));
}
#endif
