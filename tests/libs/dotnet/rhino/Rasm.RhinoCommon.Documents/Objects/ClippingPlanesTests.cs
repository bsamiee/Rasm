using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Objects;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ClippingPlanesTests(Fixtures fixtures) {
    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task DetachingAHiddenPlaneFromOneViewportLeavesItsOtherViewportAndDepthIntact() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        await RhinoHost.RunAsync((
            from first in IO.lift(() => Assert.IsType<RhinoView>(doc.Views.ActiveView, exactMatch: false).MainViewport.Id)
            from extra in RhinoHost.View(doc, nameof(ClippingPlanesTests), DefinedViewportProjection.Top, new(320, 240))
            let second = extra.MainViewport.Id
            from id in ClippingPlanes.Add(doc, Plane.WorldXY, [ClippingPlanes.Viewports([first, second]), ClippingPlanes.SetDepth(Some(3d))])
            from hidden in Calls.Accepted(() => doc.Objects.Hide(id, ignoreLayerMode: true))
            from committed in Commits.Commit(doc, nameof(ClippingPlanes.Detach), ClippingPlanes.Detach(doc, [first, first]), new Redraw.Silent())
            let live = Assert.IsType<ClippingPlaneObject>(doc.Objects.FindId(id))
            from observed in IO.lift(() => {
                Assert.Equal(id, Assert.Single(committed.Value));
                Assert.True(live.IsHidden);
                Assert.Equal(second, Assert.Single(live.ClippingPlaneGeometry.ViewportIds()));
                Assert.True(live.ClippingPlaneGeometry.PlaneDepthEnabled);
                Assert.Equal(3d, live.ClippingPlaneGeometry.PlaneDepth);
            })
            select unit).Bracket().OnMainThread);
    }

    [Fact]
    public async Task AnExclusionListReversesParticipationEvenWhenItsMembersAreUnchanged() {
        (bool before, bool excluded, bool other) = await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from first in IO.lift(() => doc.Objects.AddPoint(Point3d.Origin))
            let second = doc.Objects.AddPoint(new Point3d(1, 0, 0))
            from id in ClippingPlanes.Add(doc, Plane.WorldXY, [ClippingPlanes.Participation(new ClipParticipation.Only([first], []))])
            let before = Assert.IsType<ClippingPlaneObject>(doc.Objects.FindId(id)).ObjectParticipates(first)
            from changed in ObjectEdits.Edit<ClippingPlaneSurface>(doc, new ObjectTarget.Ids([id]),
                _ => [ClippingPlanes.Participation(new ClipParticipation.Except([first], []))])
            let live = Assert.IsType<ClippingPlaneObject>(doc.Objects.FindId(Assert.Single(changed)))
            select (before, live.ObjectParticipates(first), live.ObjectParticipates(second))));
        Assert.Equal((true, false, true), (before, excluded, other));
    }
}
