#if !WINDOWS
using System.Runtime.Versioning;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Hosts;
using Rasm.UI.Editing;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Wacton.Unicolour;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Widgets;

[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
[SupportedOSPlatform("macos")]
public sealed class WidgetTests(Fixtures fixtures) {

    [Fact]
    public async Task DeletingTheNativeWidgetDuringItsEditReleasesItWithoutRecreatingIt() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        TaskCompletionSource released = new(TaskCreationOptions.RunContinuationsAsynchronously);
        Atom<Seq<Point3d>> changes = Atom(Seq<Point3d>());
        StateSource<Point3d> source = new(IO.pure(Seq(Point3d.Origin)), Source.empty<Unit>(), commit => IO.lift(() => {
            Point3d point = commit.Change(Point3d.Origin).ThrowIfFail();
            changes.Swap(prior => prior.Add(point));
            Guid id = Assert.Single(doc.Objects.GetObjectList(ObjectType.AnyObject)).Id;
            Assert.True(doc.Objects.Delete(id, quiet: true));
        }));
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
                Assert.Equal(new Point3d(3, 0, 0), Assert.Single(changes.Value));
                Assert.Empty(doc.Objects.GetObjectList(ObjectType.AnyObject));
            }).OnMainThread
            from discarded in IO.liftVAsync(async environment => (await shown.Bounds.RunSafeAsync(environment)).RequireFailure().Single<Fault<RhinoReason>>())
            from missing in IO.lift(() => Assert.Equal(RhinoReason.Missing, discarded.Reason))
            select unit));
    }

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
