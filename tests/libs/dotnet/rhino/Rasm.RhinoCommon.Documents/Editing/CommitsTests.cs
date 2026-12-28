using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Tables;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Editing;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class CommitsTests {
    [Fact]
    public async Task AJoinedCommitLeavesTheCallersRecordOpenAndAllThreeWritesUndoTogether() {
        (uint serial, Recording joined, string name, uint open, Guid[] present, Guid[] restored) =
            await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
                from begun in IO.lift(() => doc.BeginUndoRecord("Outer"))
                from first in IO.lift(() => doc.Objects.AddPoint(Point3d.Origin))
                from middle in Commits.Commit(doc, "Inner", IO.lift(() => doc.Objects.AddPoint(new Point3d(1, 0, 0))))
                let open = doc.CurrentUndoRecordSerialNumber
                from last in IO.lift(() => doc.Objects.AddPoint(new Point3d(2, 0, 0)))
                from ended in Calls.Accepted(() => doc.EndUndoRecord(begun))
                let name = Assert.Single(doc.GetUndoRecords()).Description
                let ids = new[] { first, middle.Value, last }
                let present = ids.Select(id => Assert.IsType<PointObject>(doc.Objects.FindId(id)).Id).ToArray()
                from undone in Calls.Accepted(doc.Undo)
                select (begun, middle.Recording, name, open, present, ids.Where(id => doc.Objects.FindId(id) is not null).ToArray())));

        Assert.Equal((serial, "Outer"), (open, name));
        Assert.IsType<Recording.Joined>(joined);
        Assert.Distinct(present);
        Assert.Empty(restored);
    }

    [Fact]
    public async Task ARefusedJoinedEditPutsBackItsMaterialLayerAndObjectWritesAndKeepsTheCallersEarlierWrite() {
        Error refusal = Error.New(nameof(ARefusedJoinedEditPutsBackItsMaterialLayerAndObjectWritesAndKeepsTheCallersEarlierWrite));
        (uint record, uint current, Fin<Committed<Unit>> result, Guid kept, Guid[] present, Point3d location, string? stroke, int layer, bool added) =
            await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
                from record in IO.lift(() => doc.BeginUndoRecord("Survey"))
                from kept in IO.lift(() => doc.Objects.AddPoint(new Point3d(2, 3, 5)))
                let layer = Assert.IsType<PointObject>(doc.Objects.FindId(kept)).Attributes.LayerIndex
                from attempt in Commits.Commit(doc, "Finish",
                    from finish in Layers.Table.Put(doc, Some<ComponentRef<Layer>>(new ComponentRef<Layer>.ByName("Finish")), [])
                    from mark in IO.lift(() => doc.Objects.AddPoint(Point3d.Origin))
                    from styled in ObjectEdits.Attributes(doc, new ObjectTarget.Ids([kept]), _ => [Step.Of<ObjectAttributes>(attributes => {
                        attributes.LayerIndex = finish.Index;
                        return attributes.SetUserString("Stroke", "Bold");
                    })])
                    from moved in ObjectEdits.Edit<Point>(doc, new ObjectTarget.Ids([kept]), static _ => [Step.Transformed<Point>(Transform.Translation(7, 0, 0))])
                    from refused in IO.fail<Unit>(refusal)
                    select refused, new Redraw.Silent()).Try().Run().As()
                let current = doc.CurrentUndoRecordSerialNumber
                let live = Assert.IsType<PointObject>(doc.Objects.FindId(kept))
                let present = doc.Objects.GetObjectList(new ObjectEnumeratorSettings()).Select(static found => found.Id).ToArray()
                from finish in Layers.Table.TryFind(doc, new ComponentRef<Layer>.ByName("Finish"))
                from ended in Calls.Accepted(() => doc.EndUndoRecord(record))
                select (record, current, attempt, kept, present, live.PointGeometry.Location, live.Attributes.GetUserString("Stroke"),
                    live.Attributes.LayerIndex - layer, finish.IsSome)));

        Assert.Same(refusal, result.RequireFailure());
        Assert.Equal(record, current);
        Assert.Equal([kept], present);
        Assert.Equal((new Point3d(2, 3, 5), (string?)null, 0, false), (location, stroke, layer, added));
    }

    [Fact]
    public async Task AnEmptyCommitCannotClaimThePreviousUndoRecord() {
        (Recording empty, uint previous, uint remaining) = await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from previous in IO.lift(() => doc.BeginUndoRecord("Place datum"))
            from placed in Calls.Accepted(() => doc.Objects.AddPoint(Point3d.Origin) != Guid.Empty)
            from ended in Calls.Accepted(() => doc.EndUndoRecord(previous))
            from empty in Commits.Commit(doc, "Nothing", unitIO, new Redraw.Silent())
            select (empty.Recording, previous, Assert.Single(doc.GetUndoRecords()).SerialNumber)));

        Assert.IsType<Recording.Empty>(empty);
        Assert.Equal(previous, remaining);
    }

    [Fact]
    public Task CancellationRollsBackTheOwnedUndoRecord()
        => RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            (from source in use(static environment => CancellationTokenSource.CreateLinkedTokenSource(environment.Token))
             from scope in use(() => EnvIO.New(token: source.Token))
             from failure in IO.liftAsync(() => Session.StartAsync(Commits.Commit(doc, "Canceled",
                 Layers.Table.Put(doc, Some<ComponentRef<Layer>>(new ComponentRef<Layer>.ByName("A")), []) >> RhinoHost.CancelBeforeResume(source),
                 new Redraw.Silent()).Scoped(Some(scope))))
             from checkedState in IO.lift(() => {
                 Assert.True(failure.RequireFailure().Single<Error>().Is(Errors.Cancelled));
                 Assert.Null(doc.Layers.FindName("A"));
                 Assert.Equal(0u, doc.CurrentUndoRecordSerialNumber);
                 Assert.Empty(doc.GetUndoRecords());
                 Assert.Empty(doc.GetRedoRecords());
             })
             select unit).Bracket()));

    [Fact]
    public Task CommitInADocumentWithUndoRecordingOffWritesWithoutARecordAndSaysSo()
        => RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from disabled in IO.lift(() => { doc.UndoRecordingEnabled = false; })
            from committed in Commits.Commit(doc, "Place datum", IO.lift(() => doc.Objects.AddPoint(Point3d.Origin)), new Redraw.Silent())
            from verified in IO.lift(() => {
                Assert.IsType<Recording.Unrecorded>(committed.Recording);
                Assert.Equal(committed.Value, Assert.Single(doc.Objects).Id);
                Assert.Empty(doc.GetUndoRecords());
            })
            select unit));

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task AFailedDrawRestoresTheCallersRedrawPolicy(bool enabled) {
        Error refusal = Error.New("No contour");
        (Fin<Unit> result, bool after) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from setup in IO.lift(() => doc.Views.EnableRedraw(enabled, redrawDocument: false, redrawLayers: false))
            from result in Commits.Drawn(doc, new Redraw.Suppressed(Deferred: false, RepaintLayers: false),
                IO.lift(() => Assert.False(doc.Views.RedrawEnabled)) >> IO.fail<Unit>(refusal)).Try().Run().As()
            select (result, doc.Views.RedrawEnabled)));

        Assert.Same(refusal, result.RequireFailure());
        Assert.Equal(enabled, after);
    }
}
