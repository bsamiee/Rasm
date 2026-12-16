using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Tables;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Objects;

public sealed class RemovalTests {
    [Fact]
    public async Task ARefusedDeleteReportsEveryProtectedPositionAndRollsBackOnlyItsOwnWrites() {
        (Fin<Committed<Seq<Guid>>> result, Guid[] before, Guid[] after, uint prior, uint[] undo, bool redo) =
            await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
                from layer in use(static () => new Layer { Name = "Survey", IsLocked = true })
                from locked in use(static () => new ObjectAttributes { Mode = ObjectMode.Locked })
                from hidden in use(static () => new ObjectAttributes { Mode = ObjectMode.Hidden })
                from protectedLayer in use(() => new ObjectAttributes { LayerIndex = doc.Layers.Add(layer) })
                from placed in Commits.Commit(doc, "Survey points", IO.lift(() => new[] {
                    doc.Objects.AddPoint(Point3d.Origin),
                    doc.Objects.AddPoint(new Point3d(1, 0, 0), locked),
                    doc.Objects.AddPoint(new Point3d(2, 0, 0)),
                    doc.Objects.AddPoint(new Point3d(3, 0, 0), hidden),
                    doc.Objects.AddPoint(new Point3d(4, 0, 0), protectedLayer),
                }), new Redraw.Silent())
                from removed in Commits.Commit(doc, "Clear survey", ObjectEdits.Remove(doc, new ObjectTarget.Ids(toSeq(placed.Value)), Prune.Delete), new Redraw.Silent()).Try().Run().As()
                select (removed, placed.Value, placed.Value.Select(id => doc.Objects.FindId(id).Id).ToArray(),
                    Assert.Single(placed.Record.ToSeq()), doc.GetUndoRecords().Select(static row => row.SerialNumber).ToArray(), doc.Redo())));

        Assert.Equal(new[] { 1, 3, 4 }.Select(index => (Some(RhinoReason.Declined), Some(index), before[index])),
            result.RequireFailure().Failures<Fault<RhinoReason>>().Map(static fault => (fault.Reason, fault.Index, Assert.IsType<Guid>(fault.Subject))));
        Assert.Equal(before, after);
        Assert.Equal(prior, Assert.Single(undo));
        Assert.False(redo);
    }

    [Fact]
    public async Task PurgeLeavesProtectedObjectsAloneAndReleasesTheOtherSerialsEvenAfterARefusal() {
        (Fin<Seq<Guid>> result, bool gone, Guid protectedId, Guid retained) = await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from layer in use(static () => new Layer { Name = "Reference", IsLocked = true })
            from attributes in use(() => new ObjectAttributes { LayerIndex = doc.Layers.Add(layer) })
            from locked in IO.lift(() => doc.Objects.AddPoint(Point3d.Origin, attributes))
            from ordinary in IO.lift(() => doc.Objects.AddPoint(new Point3d(3, 2, 1)))
            let serial = doc.Objects.FindId(ordinary).RuntimeSerialNumber
            from removed in ObjectEdits.Remove(doc, new ObjectTarget.Ids([locked, ordinary]), Prune.Purge).Try().Run().As()
            select (removed, doc.Objects.Find(serial) is null, locked, doc.Objects.FindId(locked).Id)));

        Fault<RhinoReason> refusal = result.RequireFailure().Single<Fault<RhinoReason>>();
        Assert.Equal((Some(RhinoReason.Declined), Some(0), protectedId), (refusal.Reason, refusal.Index, Assert.IsType<Guid>(refusal.Subject)));
        Assert.True(gone);
        Assert.Equal(protectedId, retained);
    }

    [Fact]
    public async Task AnExplicitOverrideDeletesInTargetOrderAndOneUndoRestoresBothProtectedModes() {
        (Guid[] order, Seq<Guid> removed, bool absent, ObjectMode[] restored) = await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from locked in use(static () => new ObjectAttributes { Mode = ObjectMode.Locked })
            from hidden in use(static () => new ObjectAttributes { Mode = ObjectMode.Hidden })
            from first in IO.lift(() => doc.Objects.AddPoint(Point3d.Origin, locked))
            from second in IO.lift(() => doc.Objects.AddPoint(new Point3d(1, 0, 0), hidden))
            let ids = new[] { second, first }
            from deleted in Commits.Commit(doc, "Remove references",
                ObjectEdits.Remove(doc, new ObjectTarget.Ids(toSeq(ids)), Prune.Delete, ObjectModes.Ignored), new Redraw.Silent())
            let absent = ids.All(id => doc.Objects.FindId(id) is null)
            from undone in Products.Accepted(doc.Undo)
            select (ids, deleted.Value, absent, ids.Select(id => doc.Objects.FindId(id).Attributes.Mode).ToArray())));

        Assert.Equal(order, removed);
        Assert.True(absent);
        Assert.Equal([ObjectMode.Hidden, ObjectMode.Locked], restored);
    }

    [Fact]
    public async Task AnUnresolvedIdPreventsEvenAnEarlierIrreversiblePurge() {
        Guid missing = Guid.NewGuid();
        (Guid id, Fin<Seq<Guid>> result, Guid survivor) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from id in IO.lift(() => doc.Objects.AddPoint(Point3d.Origin))
            from result in ObjectEdits.Remove(doc, new ObjectTarget.Ids([id, missing]), Prune.Purge, ObjectModes.Ignored).Try().Run().As()
            select (id, result, doc.Objects.FindId(id).Id)));

        Fault<RhinoReason> fault = Expect.FailedReason(result, RhinoReason.Missing);
        Assert.Equal(Some(1), fault.Index);
        Assert.Equal(missing, Assert.IsType<Guid>(fault.Subject));
        Assert.Equal(id, survivor);
    }
}
