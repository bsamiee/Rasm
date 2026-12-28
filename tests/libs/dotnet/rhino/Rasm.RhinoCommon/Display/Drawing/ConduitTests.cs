#if !WINDOWS
using System.Drawing;
using Rasm.RhinoCommon.Display.Drawing;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Viewport;
using Rhino;
using Rhino.Display;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Display.Drawing;

// --- [TESTS] ---------------------------------------------------------------------------

[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
public sealed class ConduitTests(Fixtures fixtures) {
    [Fact]
    public async Task ACullingChannelScopedToUnselectedObjectsLeavesSelectedObjectsDrawn() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Atom<Seq<Guid>> drawn = Atom(Seq<Guid>());
        await RhinoHost.RunAsync(RhinoHost.Native(
            from view in RhinoHost.View(doc, nameof(ConduitTests), DefinedViewportProjection.Top, new Size(240, 180))
            let bound = new ConduitBinding.Bound(doc, [new ViewportSet.One(new ViewportTarget.Serial(view.RuntimeSerialNumber))])
            from placed in IO.lift(() => (Selected: doc.Objects.AddPoint(new Point3d(-2, 0, 0)), Unselected: doc.Objects.AddPoint(new Point3d(2, 0, 0))))
            from framed in IO.lift(() => {
                Assert.True(doc.Objects.Select(placed.Selected));
                Assert.True(view.ActiveViewport.ZoomBoundingBox(new BoundingBox(new Point3d(-4, -3, -1), new Point3d(4, 3, 1))));
            })
            from culled in new ViewConduit(new ConduitChannel.Culling(static _ => true)) {
                Binding = bound,
                Scope = new ObjectScope { Selection = SelectionFilter.Unselected },
            }.Enable(new Redraw.Silent())
            from recorded in new ViewConduit(new ConduitChannel.AfterObject(args => _ = drawn.Swap(held => held.Add(args.RhinoObject.Id)))) { Binding = bound }
                .Enable(new Redraw.Silent())
            from observed in IO.lift(() => {
                using Bitmap image = view.CaptureToBitmap(view.ActiveViewport.Size, grid: false, worldAxes: false, cplaneAxes: false);
                Assert.Contains(placed.Selected, drawn.Value);
                Assert.DoesNotContain(placed.Unselected, drawn.Value);
            })
            select unit));
    }
}
#endif
