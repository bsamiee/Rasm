using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Objects;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class SelectionsTests {
    [Fact]
    public async Task ReplacingWithAMissingGripLeavesTheExistingSelectionIntact() {
        (Guid held, Guid owner, Fin<Unit> result, Guid selected) = await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from held in IO.lift(() => doc.Objects.AddPoint(Point3d.Origin))
            let owner = doc.Objects.AddLine(Point3d.Origin, new Point3d(2, 3, 5))
            from selected in Calls.Accepted(() => doc.Objects.Select(held))
            from result in new Selection([], [], [(owner, 0)]).Select(doc, SelectionChange.Replaced).Try().Run().As()
            select (held, owner, result, Assert.Single(doc.Objects.GetSelectedObjects(includeLights: false, includeGrips: false)).Id)));

        Fault<RhinoReason> missing = Expect.FailedReason(result, RhinoReason.Missing);
        Assert.Equal((owner, 0), Assert.IsType<(Guid, int)>(missing.Subject));
        Assert.Equal(held, selected);
    }

    [Fact]
    public async Task RemovingOneSelectionPreservesItsNeighborsPersistentState() {
        (int removed, int remaining) = await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from first in IO.lift(() => doc.Objects.AddPoint(Point3d.Origin))
            let other = doc.Objects.AddPoint(new Point3d(2, 3, 5))
            from selected in new Selection([(first, ObjectSelection.Selected), (other, ObjectSelection.Persistent)], [], [])
                .Select(doc, SelectionChange.Replaced)
            from removed in new Selection([(first, ObjectSelection.Selected)], [], []).Select(doc, SelectionChange.Removed)
            select (Assert.IsType<RhinoObject>(doc.Objects.FindId(first), exactMatch: false).IsSelected(false),
                Assert.IsType<RhinoObject>(doc.Objects.FindId(other), exactMatch: false).IsSelected(false))));
        Assert.Equal((0, 2), (removed, remaining));
    }
}
