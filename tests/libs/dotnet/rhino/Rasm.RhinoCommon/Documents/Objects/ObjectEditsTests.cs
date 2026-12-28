using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Tables;
using Rhino;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Objects;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ObjectEditsTests(Fixtures fixtures) {

    // --- [REPLACEMENTS]

    [Fact]
    public async Task AnEqualCopyIsReleasedWithoutReplacingTheBorrowedGeometryOrRecordingUndo()
        => await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
                from id in IO.lift(() => doc.Objects.AddPoint(new Point3d(2, 3, 5)))
                let original = Assert.IsType<PointObject>(doc.Objects.FindId(id))
                let serial = original.RuntimeSerialNumber
                let live = Assert.IsType<Point>(original.Geometry)
                from commit in Commits.Record(doc, nameof(ObjectEdits.Edit),
                    ObjectEdits.Edit<Point, Point>(doc, new ObjectTarget.Ids([id]), static (_, point) =>
                        IO.lift(() => new Point(point.Location)).Map(static copy => (copy, copy))), new Redraw.Silent())
                let row = Assert.Single(commit.Value)
                from observed in IO.lift(() => {
                    Assert.Equal(id, row.Id);
                    Assert.True(row.Result.Disposed);
                    Assert.False(live.Disposed);
                    Assert.Equal(serial, Assert.IsType<PointObject>(doc.Objects.FindId(id)).RuntimeSerialNumber);
                    Assert.IsNotType<Recording.Own>(commit.Recording);
                })
                select unit));

    [Fact]
    public async Task ARefusedEditLeavesTheObjectSomethingElsePutUnderTheSameIdWhileItRan() {
        Point3d revision = new(2, 11, 0);
        (Guid original, Fin<Seq<Guid>> result, Point3d surviving) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from id in IO.lift(() => doc.Objects.AddPoint(Point3d.Origin))
            from elsewhere in IO.lift(static () => Assert.IsType<ExecutionContext>(ExecutionContext.Capture()))
            from write in ObjectEdits.Edit<Point>(doc, new ObjectTarget.Ids([id]), _ => [Step.Of<Point>(point => {
                ExecutionContext.Run(elsewhere, _ => Assert.True(doc.Objects.Replace(id, revision)), state: null);
                point.Location = new Point3d(3, 5, 7);
                return true;
            })]).Try().Run().As()
            select (id, write, Assert.IsType<PointObject>(doc.Objects.FindId(id)).PointGeometry.Location)));

        Assert.Equal(original, Assert.IsType<Guid>(Expect.FailedReason(result, RhinoReason.Mismatched).Subject));
        Assert.Equal(revision, surviving);
    }

    [Fact]
    public async Task ATypeMismatchAfterAnEditRollsBackTheEarlierObjectAndIdentifiesTheOffender() {
        (Guid line, Fin<Seq<Guid>> outcome, Point3d restored) = await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from protects in use(static () => new ObjectAttributes { Mode = ObjectMode.Locked })
            let locked = doc.Objects.AddPoint(new Point3d(1, 0, 0), protects)
            let point = doc.Objects.AddPoint(Point3d.Origin)
            let line = doc.Objects.AddLine(Point3d.Origin, new Point3d(2, 3, 5))
            from result in ObjectEdits.Edit<Point>(doc, new ObjectTarget.Ids([locked, point, line]), static _ => [Step.Transformed<Point>(Transform.Translation(3, 5, 7))])
                .Try().Run().As()
            select (line, result, Assert.IsType<PointObject>(doc.Objects.FindId(point)).PointGeometry.Location)));

        Fault<RhinoReason> failure = Expect.FailedReason(outcome, RhinoReason.Mismatched);
        Assert.Equal((line, Some(2)), (Assert.IsType<Guid>(failure.Subject), failure.Index));
        Assert.Equal(Point3d.Origin, restored);
    }

    [Fact]
    public async Task AHostExceptionFromAnEditStaysThatExceptionInPlaceOfADeclinedRow() {
        InvalidOperationException cause = new();
        Fin<Seq<Guid>> outcome = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            IO.lift(() => doc.Objects.AddPoint(Point3d.Origin))
                .Bind(point => ObjectEdits.Edit<Point>(doc, new ObjectTarget.Ids([point]), _ => [Step.Of<Point>(_ => throw cause)]).Try().Run().As())));

        Assert.Same(cause, outcome.RequireFailure().ToException());
    }

    // --- [BACKGROUND]

    [Fact]
    public async Task ABackgroundEditWritesWhatStoodStillInOneStepAndReportsWhatMovedOrWentMeanwhile() {
        (Seq<Guid> ids, Seq<(Guid Id, Fin<Unit> Outcome)> outcomes, Seq<Option<Point3d>> after, int steps, Seq<Option<Point3d>> undone) =
            await RhinoHost.RunAsync(RhinoHost.Headless(static doc => {
                Seq<Option<Point3d>> Locations(Seq<Guid> ids) => ids.Map(id => Optional(doc.Objects.FindId(id) as PointObject).Map(static found => found.PointGeometry.Location)).Strict();
                return from ids in IO.lift(() => Seq(0d, 1d, 2d, 3d).Map(x => doc.Objects.AddPoint(new Point3d(x, 0, 0))).Strict())
                       from outcomes in ObjectEdits.EditInBackground<Point>(doc, "Raise", new ObjectTarget.Ids(ids), point => IO.lift(() => {
                           Assert.True(point.Location.X switch {
                               1d => doc.Objects.Replace(ids[1], new Point3d(1, 9, 0)),
                               2d => doc.Objects.Delete(ids[2], quiet: true),
                               _ => true,
                           });
                           point.Location += Vector3d.ZAxis;
                           return point;
                       }), workers: Some(1))
                       let after = Locations(ids)
                       let steps = doc.GetUndoRecords().Count(static record => record.Description is "Raise")
                       from reverted in UndoRecords.Move(doc, -1)
                       select (ids, outcomes, after, steps, Locations(ids));
            }));

        Assert.Equal(ids, outcomes.Map(static row => row.Id));
        Assert.True(outcomes[0].Outcome.IsSucc && outcomes[3].Outcome.IsSucc);
        Assert.Equal(Some(1), Expect.FailedReason(outcomes[1].Outcome, RhinoReason.Mismatched).Index);
        Assert.Equal(Some(2), Expect.FailedReason(outcomes[2].Outcome, RhinoReason.Missing).Index);
        Assert.Equal(1, steps);
        Assert.Equal([Some(new Point3d(0, 0, 1)), Some(new Point3d(1, 9, 0)), None, Some(new Point3d(3, 0, 1))], after);
        Assert.Equal([Some(new Point3d(0, 0, 0)), Some(new Point3d(1, 9, 0)), None, Some(new Point3d(3, 0, 0))], undone);
    }

    // --- [REMOVALS]

    [Fact]
    public async Task ADeleteReportsEveryProtectedObjectAndTakesThemInOneUndoOnceProtectionIsIgnored() {
        (Guid[] placed, Fin<Seq<Guid>> refused, bool standing, string[] undo, int redo, Seq<Guid> removed, bool gone, ObjectMode[] restored) =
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
                from refused in ObjectEdits.Remove(doc, new ObjectTarget.Ids(toSeq(placed)), Prune.Delete).Try().Run().As()
                let standing = placed.All(id => doc.Objects.FindId(id) is not null)
                let undo = doc.GetUndoRecords().Select(static record => record.Description).ToArray()
                let redo = doc.GetRedoRecords().Length
                let ids = new[] { placed[3], placed[1] }
                from removed in ObjectEdits.Remove(doc, new ObjectTarget.Ids(toSeq(ids)), Prune.Delete, ObjectModes.Ignored)
                let gone = ids.All(id => doc.Objects.FindId(id) is null)
                from undone in Calls.Accepted(doc.Undo)
                select (placed, refused, standing, undo, redo, removed, gone, ids.Select(id => Assert.IsType<PointObject>(doc.Objects.FindId(id)).Attributes.Mode).ToArray())));

        Assert.Equal(Seq(1, 3, 4).Map(index => (Some(RhinoReason.Declined), Some(index), placed[index])),
            refused.RequireFailure().Failures<Fault<RhinoReason>>().Map(static fault => (fault.Reason, fault.Index, Assert.IsType<Guid>(fault.Subject))));
        Assert.Equal((true, 0), (standing, redo));
        Assert.Equal(["Survey points"], undo);
        Assert.Equal([placed[3], placed[1]], removed);
        Assert.True(gone);
        Assert.Equal([ObjectMode.Hidden, ObjectMode.Locked], restored);
    }

    [Fact]
    public async Task APurgeTakesNothingBesideAnUnknownIdAndLeavesOnlyProtectedObjects() {
        Guid missing = Guid.NewGuid();
        (Fin<Seq<Guid>> unknown, bool standing, Fin<Seq<Guid>> partial, bool gone, Guid locked, bool kept) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from layer in use(static () => new Layer { Name = "Reference", IsLocked = true })
            from attributes in use(() => new ObjectAttributes { LayerIndex = doc.Layers.Add(layer) })
            let locked = doc.Objects.AddPoint(Point3d.Origin, attributes)
            let ordinary = doc.Objects.AddPoint(new Point3d(3, 2, 1))
            let serial = Assert.IsType<RhinoObject>(doc.Objects.FindId(ordinary), exactMatch: false).RuntimeSerialNumber
            from unknown in ObjectEdits.Remove(doc, new ObjectTarget.Ids([ordinary, missing]), Prune.Purge, ObjectModes.Ignored).Try().Run().As()
            let standing = doc.Objects.Find(serial) is not null
            from partial in ObjectEdits.Remove(doc, new ObjectTarget.Ids([locked, ordinary]), Prune.Purge).Try().Run().As()
            select (unknown, standing, partial, doc.Objects.Find(serial) is null, locked, doc.Objects.FindId(locked) is not null)));

        Fault<RhinoReason> absent = Expect.FailedReason(unknown, RhinoReason.Missing);
        Assert.Equal((Some(1), missing, true), (absent.Index, Assert.IsType<Guid>(absent.Subject), standing));
        Fault<RhinoReason> unfinished = partial.RequireFailure().Single<Fault<RhinoReason>>();
        Fault<RhinoReason> refusal = unfinished.Inner.IfNone(Errors.None).Single<Fault<RhinoReason>>();
        Assert.Equal(Some(RhinoReason.Unfinished), unfinished.Reason);
        Assert.Equal((Some(RhinoReason.Declined), Some(0), locked), (refusal.Reason, refusal.Index, Assert.IsType<Guid>(refusal.Subject)));
        Assert.Equal((true, true), (gone, kept));
    }

    // --- [SECTIONS]

    [Fact]
    public async Task ASectionAcrossTwoSolidsReturnsTheirDistinctPerimetersInTargetOrderAndLeavesTheActiveDocumentInPlace() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        (uint? before, double[] lengths, uint? after) = await RhinoHost.RunAsync((
            from first in use(static () => Brep.CreateFromBox(new BoundingBox(0, 0, -1, 2, 3, 1)))
            from second in use(static () => Brep.CreateFromBox(new BoundingBox(5, 0, -1, 10, 7, 1)))
            let one = doc.Objects.AddBrep(first)
            let two = doc.Objects.AddBrep(second)
            let prior = RhinoDoc.ActiveDoc?.RuntimeSerialNumber
            from cuts in ObjectEdits.Sections(doc, new ObjectTarget.Ids([two, one]), Plane.WorldXY, nameof(Plane.WorldXY))
            select (prior, cuts.Map(static cut => double.Round(Assert.IsType<Curve>(cut.Geometry, exactMatch: false).GetLength(), 3, MidpointRounding.ToEven)).ToArray(),
                RhinoDoc.ActiveDoc?.RuntimeSerialNumber)).Bracket().OnMainThread);

        Assert.Equal(before, after);
        Assert.Equal([24d, 10d], lengths);
    }

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task ASectionOfADocumentOtherThanTheActiveOneRefusesBeforeCutting() {
        RhinoDoc active = await fixtures.TakeAsync(RhinoHost.Document);
        (uint serial, uint? inFront, Fin<Seq<GeometryPair>> outcome) = await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from solid in use(static () => Brep.CreateFromBox(new BoundingBox(0, 0, -1, 2, 3, 1)))
            let id = doc.Objects.AddBrep(solid)
            let inFront = RhinoDoc.ActiveDoc?.RuntimeSerialNumber
            from outcome in ObjectEdits.Sections(doc, new ObjectTarget.Ids([id]), Plane.WorldXY, nameof(Plane.WorldXY)).Try().Run().As()
            select (doc.RuntimeSerialNumber, inFront, outcome)));

        Assert.Equal(active.RuntimeSerialNumber, inFront);
        Assert.Equal(serial, Assert.IsType<uint>(Expect.FailedReason(outcome, RhinoReason.Unavailable).Subject));
    }
}
