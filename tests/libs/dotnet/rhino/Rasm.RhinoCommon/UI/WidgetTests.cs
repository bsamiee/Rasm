#if !WINDOWS
using System.Runtime.Versioning;
using Rasm.RhinoCommon.Widgets;
using Rhino;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Tests.UI;

// --- [OPERATIONS] ----------------------------------------------------------------------

[Collection(typeof(Grasshopper2PlugIn))]
[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
[SupportedOSPlatform("macos")]
public sealed class WidgetTests(Fixtures fixtures) {

    [Fact]
    public async Task DeletingTheNativeWidgetDuringItsEditReleasesItWithoutRecreatingIt() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        TaskCompletionSource released = new(TaskCreationOptions.RunContinuationsAsynchronously);
        await RhinoHost.RunAsync(NativeHost.With(
            from changes in atomIO(Seq<Point3d>())
            let binding = new WidgetBinding<Point3d>(IO.pure(Point3d.Origin), edit =>
                edit.Applied.Traverse(change => IO.lift(() => {
                    Point3d point = change(Point3d.Origin).ThrowIfFail();
                    changes.Swap(prior => prior.Add(point));
                    Guid id = Assert.Single(doc.Objects.GetObjectList(ObjectType.AnyObject)).Id;
                    Assert.True(doc.Objects.Delete(id, quiet: true));
                })).As().Map(unit)) {
                Changed = Some(new HostEvent<Unit>(nameof(released), (_, _) => use(() => released, static completion => ignore(completion.TrySetResult())).Map(unit))),
                Transformed = Some<Func<Point3d, Transform, Fin<Point3d>>>(static (point, transform) => transform * point),
            }
            from shown in Hosts.Show(binding, static _ => new Part(new Primitive.Path(Point3d.Origin, new Point3d(2, 0, 0))), new WidgetHost.ObjectHost(doc, "Test widget", "Test widgets"))
            from bounds in shown.Bounds
            from edited in IO.lift(() => {
                Guid id = Assert.Single(doc.Objects.GetObjectList(ObjectType.AnyObject)).Id;
                _ = doc.Objects.Transform(id, Transform.Translation(3, 0, 0), deleteOriginal: true);
            })
            from retired in IO.liftAsync(environment => released.Task.WaitAsync(TimeSpan.FromSeconds(10), TimeProvider.System, environment.Token).ToUnit())
            from verified in IO.lift(() => {
                Assert.Equal(new Point3d(3, 0, 0), Assert.Single(changes.Value));
                Assert.Empty(doc.Objects.GetObjectList(ObjectType.AnyObject));
            }).OnUiThread()
            from discarded in IO.liftVAsync(async environment => (await shown.Bounds.RunSafeAsync(environment)).RequireFailure().Single<Fault<RhinoReason>>())
            from missing in IO.lift(() => Assert.Equal(RhinoReason.Missing, discarded.Reason))
            select unit));
    }
}
#endif
