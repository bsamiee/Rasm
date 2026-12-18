using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Tables;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Tables;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class GroupsTests {
    [Fact]
    public async Task ReconcilingOneGroupDropsOnlyItsOwnMembershipFromASharedLockedObject()
        => await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
                from first in IO.lift(() => doc.Objects.AddPoint(Point3d.Origin))
                let shared = doc.Objects.AddPoint(new Point3d(1, 0, 0))
                let added = doc.Objects.AddPoint(new Point3d(2, 0, 0))
                let frame = doc.Groups.Add("Frame", [first, shared])
                let other = doc.Groups.Add("Survey", [shared])
                from locked in Calls.Accepted(() => doc.Objects.Lock(shared, ignoreLayerMode: true))
                let spec = new GroupSpec("Frame", new ObjectTarget.Ids([added, first]))
                from changes in Groups.Reconcile(doc, [spec])
                from observed in IO.lift(() => {
                    Assert.Equal(toHashSet(Seq(first, added)), toHashSet(doc.Groups.GroupMembers(frame).Select(static obj => obj.Id)));
                    Assert.Equal(shared, Assert.Single(doc.Groups.GroupMembers(other)).Id);
                    Assert.True(Assert.IsType<RhinoObject>(doc.Objects.FindId(shared), exactMatch: false).IsLocked);
                })
                select unit));
}
