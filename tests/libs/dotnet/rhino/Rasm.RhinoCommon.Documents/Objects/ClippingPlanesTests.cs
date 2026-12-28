using Rasm.RhinoCommon.Documents.Blocks;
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
            from committed in Commits.Record(doc, nameof(ClippingPlanes.Detach), ClippingPlanes.Detach(doc, [first, first]), new Redraw.Silent())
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

    // --- [FILLS]

    [Fact]
    public async Task EachPieceInsideMirroredBlocksIsCutWhereItStandsAndFilledInItsOwnStyle()
        => await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from wall in use(static () => new BoundingBox(0, 0, 0, 4, 0.3, 3).ToBrep())
            from pane in use(static () => new BoundingBox(5, 0, 0, 6, 0.3, 3).ToBrep())
            from masonry in use(static () => Dressed("wall", 2))
            from glazing in use(static () => Dressed("pane", 3))
            from house in IO.lift(() => {
                InstanceDefinition bay = doc.InstanceDefinitions[doc.InstanceDefinitions.Add("Bay", "", Point3d.Origin, [wall, pane], [masonry, glazing])];
                using InstanceReferenceGeometry placed = new(bay.Id, Transform.Translation(10, 0, 0));
                return doc.Objects.AddInstanceObject(doc.InstanceDefinitions.Add("House", "", Point3d.Origin, [placed]), Transform.Mirror(Plane.WorldYZ));
            })
            from level in ClippingPlanes.Add(doc, new Plane(new Point3d(0, 0, 1), Vector3d.ZAxis), [])
            from side in ClippingPlanes.Add(doc, new Plane(new Point3d(-12, 0, 0), Vector3d.XAxis), [])
            let planes = new ObjectTarget.Ids([level, side])
            from whole in ClippingPlanes.FillsStyled(doc, planes, unclippedFills: true)
            from shown in ClippingPlanes.Fills(doc, planes)
            from compared in IO.lift(() => {
                Assert.Equal([("wall", level, 1.2), ("wall", side, 0.9), ("pane", level, 0.3)], whole.Map(static row => Cut(row.Piece, row.Plane, row.Fills)));
                Assert.Equal([("wall", level, 0.6), ("wall", side, 0.6)], shown.Map(static row => Cut(row.Piece, row.Plane, row.Fills)));
                Assert.Equal([2d, 2d, 3d], whole.Map(static row => row.Style.Section.HatchScale));
                Assert.All(whole, row => Assert.Equal(house, row.Piece.Owner.Id));
            })
            select unit));

    [Fact]
    public async Task APlaneWithADepthCutsAgainAtItsFarFaceAndEndsTheFillsOfOtherPlanesThere()
        => await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from wall in use(static () => new BoundingBox(0, 0, 0, 4, 0.3, 3).ToBrep())
            from masonry in use(static () => Dressed("wall", 2))
            from added in IO.lift(() => doc.Objects.AddBrep(wall, masonry))
            from slab in ClippingPlanes.Add(doc, new Plane(new Point3d(0, 0, 1), Vector3d.ZAxis), [ClippingPlanes.SetDepth(Some(1.5))])
            from side in ClippingPlanes.Add(doc, new Plane(new Point3d(2, 0, 0), Vector3d.XAxis), [])
            let planes = new ObjectTarget.Ids([slab, side])
            from whole in ClippingPlanes.Fills(doc, planes, unclippedFills: true)
            from shown in ClippingPlanes.Fills(doc, planes)
            from compared in IO.lift(() => {
                Assert.Equal([("wall", slab, 2.4), ("wall", side, 0.9)], whole.Map(static row => Cut(row.Piece, row.Plane, row.Fills)));
                Assert.Equal([("wall", slab, 1.2), ("wall", side, 0.45)], shown.Map(static row => Cut(row.Piece, row.Plane, row.Fills)));
                Assert.Equal([1d, 2.5], shown[0].Fills.Map(static fill => double.Round(fill.GetBoundingBox(accurate: true).Center.Z, 6)));
            })
            select unit));

    private static ObjectAttributes Dressed(string name, double scale) {
        using SectionStyle poche = new() { HatchScale = scale };
        ObjectAttributes held = new() { Name = name, SectionAttributesSource = ObjectSectionAttributesSource.FromObject };
        held.SetCustomSectionStyle(poche);
        return held;
    }

    private static (string Name, Guid Plane, double Area) Cut(PlacedObject piece, ClippingPlaneObject plane, Seq<Brep> fills)
        => (piece.Object.Attributes.Name, plane.Id, double.Round(fills.Sum(static fill => fill.GetArea()), 6));
}
