#if !WINDOWS
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Interaction;
using System.Globalization;
using System.Runtime.Versioning;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Hosts;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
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

    // --- [EDITS]

    [Fact]
    public async Task DeletingTheNativeWidgetDuringItsEditReleasesItWithoutRecreatingIt() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        TaskCompletionSource released = new(TaskCreationOptions.RunContinuationsAsynchronously);
        TaskCompletionSource<Point3d> changed = new(TaskCreationOptions.RunContinuationsAsynchronously);
        StateSource<Point3d> source = new(IO.pure(Seq(Point3d.Origin)), Source.empty<Unit>(), commit => IO.lift(() => commit.Change(Point3d.Origin)).Bind(point => IO.lift(() => {
            changed.SetResult(point);
            Guid id = Assert.Single(doc.Objects.GetObjectList(ObjectType.AnyObject)).Id;
            Assert.True(doc.Objects.Delete(id, quiet: true));
        })));
        await RhinoHost.RunAsync(RhinoHost.Native(
            from shown in new WidgetDefinition<Point3d>(static _ => new WidgetPart(new Primitive.Path(Point3d.Origin, new Point3d(2, 0, 0))))
                .Show(new WidgetSource<Point3d>.State(source, new WidgetHost.DocumentObject(doc, new ObjectName("Test widget", "Test widgets"))) {
                    Responses = new ObjectResponses<Point3d> {
                        Transformed = Some<Func<Point3d, Transform, Fin<Point3d>>>(static (point, transform) => transform * point),
                        Removed = Some<Func<Guid, IO<Unit>>>(_ => IO.lift(() => ignore(released.TrySetResult()))),
                    },
                })
            from edited in IO.lift(() => {
                Guid id = Assert.Single(doc.Objects.GetObjectList(ObjectType.AnyObject)).Id;
                _ = doc.Objects.Transform(id, Transform.Translation(3, 0, 0), deleteOriginal: true);
            })
            from retired in IO.liftAsync(environment =>
                released.Task.WaitAsync(TimeSpan.FromSeconds(10), TimeProvider.System, environment.Token).ToUnit())
            from verified in IO.lift(() => {
                Assert.True(changed.Task.IsCompletedSuccessfully);
                Assert.Empty(doc.Objects.GetObjectList(ObjectType.AnyObject));
            }).OnMainThread
            from applied in IO.liftAsync(environment => changed.Task.WaitAsync(environment.Token))
            from transformed in IO.lift(() => Assert.Equal(new Point3d(3, 0, 0), applied))
            from discarded in IO.liftVAsync(async environment => (await shown.Bounds.RunSafeAsync(environment)).RequireFailure().Single<Fault<RhinoReason>>())
            from missing in IO.lift(() => Assert.Equal(RhinoReason.Missing, discarded.Reason))
            select unit));
    }

    private static IO<(WidgetState<T> Initial, HostEvent<WidgetState<T>> Changed)> States<T>(RhinoDoc doc, StateSource<T> source) where T : notnull
        => from current in atomIO(Option<WidgetState<T>>.None)
           from shown in new WidgetDefinition<T>(state => ignore(current.Swap(_ => Some(state))).Return(Widget.Empty))
               .Show(new WidgetSource<T>.State(source, new WidgetHost.Overlay { Document = Some(doc) }))
           select (Assert.Single(current.Value.ToSeq()), HostEvent.Of(current).Choose(static state => state));

    [Fact(Timeout = 30_000)]
    public async Task HoldingAFieldOnOneItemDoesNotHoldItsSiblingWithTheSameValue() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Property<int, int> field = new(new Key.Named(nameof(field)), nameof(field), static value => Some(value)) {
            Write = Some<Func<int, int, Fin<int>>>(static (_, next) => next),
        };
        Seq<bool> held = await RhinoHost.RunAsync(RhinoHost.Bound(
            from states in States(doc, StateSource.Held(Seq(3, 3)))
            let items = states.Initial.Each(identity, static (_, values) => values)
            from editing in RhinoHost.Observed(states.Changed.Choose(static state => Conversions.Present(state.Held, state)),
                items[1].Of(field).Write(EditPhase.Begin, 3))
            select editing.Each(identity, static (_, values) => values).Map(item => item.Holds(field)).Strict())).WaitAsync(TestContext.Current.CancellationToken);
        Assert.Equal([false, true], held);
    }

    [Fact]
    public async Task EqualTargetsRefuseConflictingResultsBeforeEitherIsWritten() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        StateSource<int> targets = StateSource.Merged(Seq(StateSource.Held(3), StateSource.Held(3)));
        Atom<int> next = Atom(3);
        (Fin<Unit> attempted, Seq<int> after) = await RhinoHost.RunAsync(RhinoHost.Bound(
            from states in States(doc, targets)
            let edit = states.Initial.Run(nameof(next), _ => next.SwapIO(static value => value + 1))
            from result in IO.liftVAsync(env => edit.Ran([], Point3d.Origin).RunSafeAsync(env))
            from values in targets.Read
            select (result, values)));
        Assert.Equal(nameof(next), Expect.FailedReason(attempted, RhinoReason.Repeated).Subject);
        Assert.Equal(Seq(3, 3), after);
    }

    // --- [BOUNDS]

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task ASectorBoundsItsWholeSweptArcAroundItsOverriddenOrigin(bool native) {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        IO<BoundingBox> measured = new WidgetDefinition<Unit>(static _ => new Widget(new WidgetPart(new Primitive.Sector(Plane.WorldXY, 2d, 0d, Math.PI) {
            Origin = Some<ScalarPoint>(new Point3d(5d, 0d, 0d)),
        }))).Show(new WidgetSource<Unit>.State(StateSource.Held(unit), new WidgetHost.Overlay { Document = Some(doc) })).Bind(static shown => shown.Bounds);
        BoundingBox bounds = await RhinoHost.RunAsync(native ? RhinoHost.Native(measured) : RhinoHost.Bound(measured));

        RhinoHost.PointsClose(new Point3d(3d, 0d, 0d), bounds.Min, RhinoMath.SqrtEpsilon);
        RhinoHost.PointsClose(new Point3d(7d, 2d, 0d), bounds.Max, RhinoMath.SqrtEpsilon);
    }

    [Fact]
    public async Task OneFactorScalesBothPlanarAxesOfARotatedBoxAndLeavesItsHeightAlone() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Bound<double> factor = new(new Key.Named(nameof(factor)), nameof(factor), Some(2d), static _ => unitIO);
        Plane plane = new(Point3d.Origin, new Vector3d(3d, 4d, 0d), new Vector3d(-4d, 3d, 0d));
        BoundingBox bounds = await RhinoHost.RunAsync(RhinoHost.Bound(
            from box in use(static () => new BoundingBox(0d, 0d, 0d, 2d, 1d, 3d).ToBrep())
            from shown in new WidgetDefinition<Unit>(_ => new WidgetPart(new Primitive.Geometry(box)) {
                Frame = new PartFrame.Model(plane),
                Motions = [new Motion.Scale(factor, Plane.WorldXY, Axes.XY)],
            }).Show(new WidgetSource<Unit>.State(StateSource.Held(unit), new WidgetHost.Overlay { Document = Some(doc) }))
            from measured in shown.Bounds
            select measured));
        RhinoHost.PointsClose(new Point3d(-1.6d, 0d, 0d), bounds.Min, RhinoMath.SqrtEpsilon);
        RhinoHost.PointsClose(new Point3d(2.4d, 4.4d, 3d), bounds.Max, RhinoMath.SqrtEpsilon);
    }

    // --- [CLOCKS]

    [Theory]
    [InlineData(1)]
    [InlineData(90)]
    public async Task TheDefinitionClockDrivesTransitionTimeInPlaceOfTheSystemClock(int seconds) {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        NodaTime.Duration step = NodaTime.Duration.FromSeconds(seconds);
        Seq<NodaTime.Duration> times = await RhinoHost.RunAsync(RhinoHost.Bound(
            from seen in atomIO(Seq<NodaTime.Duration>())
            from shown in new WidgetDefinition<Unit>(state => ignore(seen.Swap(held => held.Add(state.Transitions.Now))).Return(Widget.Empty)) {
                Clock = new SteppedClock(step.ToTimeSpan()),
            }.Show(new WidgetSource<Unit>.State(StateSource.Held(unit), new WidgetHost.Overlay { Document = Some(doc) }))
            select seen.Value));
        Assert.NotEmpty(times);
        Assert.All(times, now => Assert.True(now >= step && now.ToInt128Nanoseconds() % step.ToInt128Nanoseconds() == 0, string.Create(CultureInfo.InvariantCulture, $"{now} is no whole count of {step}")));
    }

    [Fact]
    public async Task PlaybackTimeOverridesTheDefinitionClockAndKeyframesTransitions() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        NodaTime.Duration played = NodaTime.Duration.FromMilliseconds(250);
        WidgetState<Unit> initial = await RhinoHost.RunAsync(RhinoHost.Bound(
            from current in atomIO(Option<WidgetState<Unit>>.None)
            from shown in new WidgetDefinition<Unit>(state => ignore(current.Swap(_ => Some(state))).Return(Widget.Empty)) { Clock = new SteppedClock(TimeSpan.FromHours(1)) }
                .Show(new WidgetSource<Unit>.State(StateSource.Held(unit), new WidgetHost.Overlay { Document = Some(doc) }) {
                    Playback = IO.pure(Some(played)),
                })
            select Assert.Single(current.Value.ToSeq())));
        Assert.Equal(played, initial.Transitions.Now);
        Assert.True(initial.Transitions.Keyframed);
    }

    // --- [HOST]

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task OutputDecidesWhetherAWidgetShowsInViewCapturesAndPrints(bool output) {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Unicolour marker = new(ColourSpace.Rgb, 1d, 0d, 1d);
        Seq<bool> drawn = await RhinoHost.RunAsync(RhinoHost.Native(
            from view in IO.lift(() => Optional(doc.Views.ActiveView).ToFin(Fault.Of(RhinoReason.Missing, nameof(doc.Views.ActiveView))))
            from framed in IO.lift(() => view.ActiveViewport.ZoomBoundingBox(new BoundingBox(-10d, -10d, -10d, 10d, 10d, 10d)))
            from shown in new WidgetDefinition<Unit>(_ => new Widget(new WidgetPart(new Primitive.Path(new Point3d(-10d, 0d, 0d), new Point3d(10d, 0d, 0d))) {
                Role = WidgetRole.Line,
                Style = new WidgetStyle { Stroke = Some<WidgetPaint>(marker), Width = Some<Scalar>(12d), Halo = None },
            }) { Output = output })
                .Show(new WidgetSource<Unit>.State(StateSource.Held(unit), new WidgetHost.Overlay { Document = Some(doc) }))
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
            }).Strict()));
        Assert.Equal(Seq(output, output), drawn);
    }

    [Fact]
    public async Task APromptOutsideACommandReservesPrintableKeysWithoutClaimingOverlayFocus() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        (rhino_input_state_flags before, rhino_input_state_flags during) = await RhinoHost.RunAsync(RhinoHost.Native(
            from idle in InputState(doc)
            from prompted in (from prior in Scopes.Acquired(IO.lift(static () => RhinoApp.CommandPrompt), static prior => IO.lift(() => RhinoApp.SetCommandPromptMessage(prior)))
                              from set in IO.lift(static () => RhinoApp.SetCommandPrompt("Pick a focus distance"))
                              from read in InputState(doc)
                              select read).Bracket()
            select (idle, prompted)));

        Assert.Equal(rhino_input_state_flags.none, before);
        Assert.Equal(rhino_input_state_flags.prompt_active, during);
    }

    private static unsafe IO<rhino_input_state_flags> InputState(RhinoDoc doc)
        => IO.lift(() => Native.Value<rhino_input_state_flags>(doc, state => HostNative.rhino_input_state_read(doc.RuntimeSerialNumber, state)));
}
#endif
