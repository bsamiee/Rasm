#if !WINDOWS
using System.Runtime.Versioning;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Hosts;
using Rasm.UI.Editing;
using Rhino;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Widgets;

// --- [OPERATIONS] ----------------------------------------------------------------------

[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
[SupportedOSPlatform("macos")]
public sealed class WidgetTests(Fixtures fixtures) {

    [Fact]
    public async Task DeletingTheNativeWidgetDuringItsEditReleasesItWithoutRecreatingIt() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        TaskCompletionSource released = new(TaskCreationOptions.RunContinuationsAsynchronously);
        await RhinoHost.RunAsync(RhinoHost.Native(
            from changes in atomIO(Seq<Point3d>())
            let source = new StateSource<Point3d>(IO.pure(Seq(Point3d.Origin)), Source.empty<Unit>(), commit => IO.lift(() => {
                Point3d point = commit.Change(Point3d.Origin).ThrowIfFail();
                changes.Swap(prior => prior.Add(point));
                Guid id = Assert.Single(doc.Objects.GetObjectList(ObjectType.AnyObject)).Id;
                Assert.True(doc.Objects.Delete(id, quiet: true));
            }))
            from shown in new WidgetDefinition<Point3d>(static _ => new WidgetPart(new Primitive.Path(Point3d.Origin, new Point3d(2, 0, 0))))
                .Show(new WidgetSource<Point3d>.State(source, new Residence.DocumentObject(doc, new ObjectName("Test widget", "Test widgets"))) {
                    Responses = new ObjectResponses<Point3d> {
                        Transformed = Some<Func<Point3d, Transform, Fin<Point3d>>>(static (point, transform) => transform * point),
                        Removed = Some<Func<Guid, IO<Unit>>>(_ => IO.lift(() => ignore(released.TrySetResult()))),
                    },
                })
            from bounds in shown.Bounds
            from edited in IO.lift(() => {
                Guid id = Assert.Single(doc.Objects.GetObjectList(ObjectType.AnyObject)).Id;
                _ = doc.Objects.Transform(id, Transform.Translation(3, 0, 0), deleteOriginal: true);
            })
            from retired in IO.liftAsync(environment => released.Task.WaitAsync(TimeSpan.FromSeconds(10), TimeProvider.System, environment.Token).ToUnit())
            from verified in IO.lift(() => {
                Assert.Equal(new Point3d(3, 0, 0), Assert.Single(changes.Value));
                Assert.Empty(doc.Objects.GetObjectList(ObjectType.AnyObject));
            }).OnMainThread
            from discarded in IO.liftVAsync(async environment => (await shown.Bounds.RunSafeAsync(environment)).RequireFailure().Single<Fault<RhinoReason>>())
            from missing in IO.lift(() => Assert.Equal(RhinoReason.Missing, discarded.Reason))
            select unit));
    }
}
#endif
