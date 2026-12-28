using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Tables;
using Rhino;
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
                from middle in Commits.Record(doc, "Inner", IO.lift(() => doc.Objects.AddPoint(new Point3d(1, 0, 0))))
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
                from attempt in Commits.Record(doc, "Finish",
                    from finish in Layers.Table.Put(doc, "Finish", [])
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
                from finish in Layers.Table.TryFind(doc, "Finish")
                from ended in Calls.Accepted(() => doc.EndUndoRecord(record))
                select (record, current, attempt, kept, present, live.PointGeometry.Location, live.Attributes.GetUserString("Stroke"),
                    live.Attributes.LayerIndex - layer, finish.IsSome)));

        Assert.Same(refusal, result.RequireFailure());
        Assert.Equal(record, current);
        Assert.Equal([kept], present);
        Assert.Equal((new Point3d(2, 3, 5), (string?)null, 0, false), (location, stroke, layer, added));
    }

    [Theory]
    [InlineData(ObjectType.InstanceReference)]
    [InlineData(ObjectType.ClipPlane)]
    [InlineData(ObjectType.Light)]
    public async Task ARefusedMoveOfALockedObjectSwapsItBackAndNeverTakesItOutOfTheDocument(ObjectType kind) {
        Error refusal = Error.New(nameof(ARefusedMoveOfALockedObjectSwapsItBackAndNeverTakesItOutOfTheDocument));
        Atom<int> returned = Atom(0);
        (Fin<Unit> result, Point3d moved, Point3d place, bool locked) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from id in IO.lift(() => Standing(doc))
            from held in Calls.Accepted(() => doc.Objects.Lock(id, ignoreLayerMode: true))
            from watched in DocumentEvents.ObjectUndeleted.In(doc).Subscribe(_ => returned.Swap(static count => count + 1))
            let reached = Atom(Point3d.Unset)
            from outcome in Commits.Commit(doc, "Survey", Commits.Commit(doc, "Refused",
                from shifted in ObjectEdits.Transform(doc, new ObjectTarget.Ids([id]), Transform.Translation(3, 5, 0), modes: ObjectModes.Ignored)
                from noted in IO.lift(() => reached.Swap(_ => Place(doc, id)))
                from refused in IO.fail<Unit>(refusal)
                select refused).Try().Run().As())
            select (outcome, reached.Value, Place(doc, id), doc.Objects.FindId(id).IsLocked)));

        Assert.Same(refusal, result.RequireFailure());
        Assert.Equal((new Point3d(4, 7, 3), new Point3d(1, 2, 3), true, 0), (moved, place, locked, returned.Value));

        Guid Standing(RhinoDoc doc) {
            using Point mark = new(Point3d.Origin);
            using Light lamp = new() { LightStyle = LightStyle.WorldPoint, Location = new Point3d(1, 2, 3) };
            return kind switch {
                ObjectType.InstanceReference => doc.Objects.AddInstanceObject(doc.InstanceDefinitions.Add("Pane", "", Point3d.Origin, [mark]), Transform.Translation(1, 2, 3)),
                ObjectType.ClipPlane => doc.Objects.AddClippingPlane(new Plane(new Point3d(1, 2, 3), Vector3d.ZAxis), 1, 1, Guid.NewGuid()),
                _ => doc.Lights[doc.Lights.Add(lamp)].Id,
            };
        }

        static Point3d Place(RhinoDoc doc, Guid id)
            => doc.Objects.FindId(id).Geometry switch {
                InstanceReferenceGeometry { Xform: var xform } => xform * Point3d.Origin,
                ClippingPlaneSurface { Plane.Origin: var origin } => origin,
                Light { Location: var location } => location,
                _ => Point3d.Unset,
            };
    }

    [Fact]
    public async Task AnEmptyCommitCannotClaimThePreviousUndoRecord() {
        (Recording empty, uint previous, uint remaining) = await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from previous in IO.lift(() => doc.BeginUndoRecord("Place datum"))
            from placed in Calls.Accepted(() => doc.Objects.AddPoint(Point3d.Origin) != Guid.Empty)
            from ended in Calls.Accepted(() => doc.EndUndoRecord(previous))
            from empty in Commits.Record(doc, "Nothing", unitIO, new Redraw.Silent())
            select (empty.Recording, previous, Assert.Single(doc.GetUndoRecords()).SerialNumber)));

        Assert.IsType<Recording.Empty>(empty);
        Assert.Equal(previous, remaining);
    }

    [Fact]
    public Task CancellationRollsBackTheOwnedUndoRecord()
        => RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            (from source in use(static environment => CancellationTokenSource.CreateLinkedTokenSource(environment.Token))
             from scope in use(() => EnvIO.New(token: source.Token))
             from failure in IO.liftAsync(() => Session.StartAsync(Commits.Record(doc, "Canceled",
                 Layers.Table.Put(doc, "A", []) >> RhinoHost.CancelBeforeResume(source),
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
            from committed in Commits.Record(doc, "Place datum", IO.lift(() => doc.Objects.AddPoint(Point3d.Origin)), new Redraw.Silent())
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
