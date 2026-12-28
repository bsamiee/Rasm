using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Tables;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Tables;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class GroupsTests {
    [Fact]
    public async Task ReconcilingOneGroupDropsOnlyItsOwnMembershipFromASharedLockedObject()
        => await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
                from first in IO.lift(() => doc.Objects.AddPoint(Point3d.Origin))
                let shared = doc.Objects.AddPoint(new Point3d(1, 0, 0))
                let added = doc.Objects.AddPoint(new Point3d(2, 0, 0))
                let frame = doc.Groups.Add("Frame", [first, shared])
                let survey = doc.Groups.Add("Survey", [shared])
                from locked in Calls.Accepted(() => doc.Objects.Lock(shared, ignoreLayerMode: true))
                let spec = new GroupSpec("Frame", new ObjectTarget.Ids([added, first]))
                from changes in Groups.Reconcile(doc, [spec])
                from repeated in Groups.Plan(doc, [spec])
                from observed in IO.lift(() => {
                    Assert.Empty(repeated);
                    Assert.Equal(toHashSet(Seq(first, added)), toHashSet(doc.Groups.GroupMembers(frame).Select(static obj => obj.Id)));
                    Assert.Equal(shared, Assert.Single(doc.Groups.GroupMembers(survey)).Id);
                    Assert.True(Assert.IsType<PointObject>(doc.Objects.FindId(shared)).IsLocked);
                })
                select unit));

    [Fact]
    public async Task RemappedObjectsTakeNewGroupsWithTheirTextAndARefusalRemovesThoseGroupsAlone()
        => await RhinoHost.RunAsync(RhinoHost.Headless(static doc => {
            Seq<Seq<int>> Worn(params Seq<Guid> ids) => ids.Map(id => toSeq(doc.Objects.FindId(id).GetGroupList()).Strict()).Strict();
            return from first in IO.lift(() => doc.Objects.AddPoint(Point3d.Origin))
                   let second = doc.Objects.AddPoint(new Point3d(1, 0, 0))
                   let original = doc.Objects.AddPoint(new Point3d(2, 0, 0))
                   let spare = doc.Groups.Add("Spare", [original])
                   let frame = doc.Groups.Add("Frame", [first, second, original])
                   let survey = doc.Groups.Add("Survey", [second, original])
                   from noted in Groups.WriteText(doc, frame, [("Phase", Some("2"))])
                   let copies = new ObjectTarget.Ids([first, second])
                   let names = doc.Groups.GroupNames(ignoreDeletedGroups: true)
                   from refused in Commits.Write(doc, Groups.RemapObjects(doc, copies) >> IO.fail<Unit>(Errors.Closed)).Try().Run().As()
                   from restored in IO.lift(() => {
                       Assert.Equal(Errors.Closed, refused.RequireFailure());
                       Assert.Equal(names, doc.Groups.GroupNames(ignoreDeletedGroups: true));
                       Assert.Equal(Seq(Seq(frame), Seq(frame, survey)), Worn(first, second));
                   })
                   from remapped in Groups.RemapObjects(doc, copies)
                   from text in Groups.ReadText(doc, remapped[frame])
                   from observed in IO.lift(() => {
                       Assert.Equal(toHashSet(Seq(frame, survey)), toHashSet(remapped.Keys));
                       Assert.Empty(remapped.Values.Intersect([spare, frame, survey]));
                       Assert.Equal(Seq(Seq(remapped[frame]), Seq(remapped[frame], remapped[survey]), Seq(spare, frame, survey)), Worn(first, second, original));
                       Assert.Equal(("Phase", "2"), Assert.Single(text.ToSeq()));
                   })
                   select unit;
        }));
}
