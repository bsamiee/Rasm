using CsCheck;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rhino;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Objects;

public sealed class ObjectEditsTests {
    [Fact]
    public async Task AnEqualCopyIsReleasedWithoutReplacingTheBorrowedGeometryOrRecordingUndo() {
        await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from id in IO.lift(() => doc.Objects.AddPoint(new Point3d(2, 3, 5)))
            let original = doc.Objects.FindId(id)
            let serial = original.RuntimeSerialNumber
            let live = Assert.IsType<Point>(original.Geometry)
            from commit in Commits.Commit(doc, nameof(ObjectEdits.Edit),
                ObjectEdits.Edit<Point, Point>(doc, new ObjectTarget.Ids([id]), static (_, point) =>
                    IO.lift(() => new Point(point.Location)).Map(static copy => (copy, copy))), new Redraw.Silent())
            let row = Assert.Single(commit.Value)
            from observed in IO.lift(() => {
                Assert.Equal(id, row.Id);
                Assert.True(row.Result.Disposed);
                Assert.False(live.Disposed);
                Assert.Equal(serial, doc.Objects.FindId(id).RuntimeSerialNumber);
                Assert.True(commit.Record.IsNone);
            })
            select unit));
    }

    [Fact]
    public async Task ATypeMismatchAfterAnEditRollsBackTheEarlierObjectAndIdentifiesTheOffender() {
        (Guid line, Fin<Committed<Seq<Guid>>> outcome, Point3d restored) = await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from point in IO.lift(() => doc.Objects.AddPoint(Point3d.Origin))
            let line = doc.Objects.AddLine(Point3d.Origin, new Point3d(2, 3, 5))
            from result in Commits.Commit(doc, nameof(ObjectEdits.Edit),
                ObjectEdits.Edit<Point>(doc, new ObjectTarget.Ids([point, line]), static _ => [Step.Transformed<Point>(Transform.Translation(3, 5, 7))]),
                new Redraw.Silent()).Try().Run().As()
            select (line, result, Assert.IsType<Point>(doc.Objects.FindId(point).Geometry).Location)));

        Fault<RhinoReason> failure = Expect.FailedReason(outcome, RhinoReason.Mismatched);
        Assert.Equal((line, Some(1)), (Assert.IsType<Guid>(failure.Subject), failure.Index));
        Assert.Equal(Point3d.Origin, restored);
    }

    [Fact]
    public void AReflectedFrameRetainsHandednessInTheSignedNormalScale()
        => ModelGrid.Frame.Select(ModelGrid.Mirror).Sample(static (frame, mirror) => {
            FrameChange change = FrameChange.Of(frame, mirror).ThrowIfFail();
            Assert.Equal(-1d, change.Scale.Z, RhinoMath.SqrtEpsilon);
            RhinoHost.PointsClose(mirror * frame.Origin, change.Frame.Origin, RhinoMath.SqrtEpsilon);
            RhinoHost.PointsClose(mirror * frame.PointAt(2, 3, 5),
                change.Frame.PointAt(2 * change.Scale.X, 3 * change.Scale.Y, 5 * change.Scale.Z), RhinoMath.SqrtEpsilon);
        });

    [Fact]
    public async Task ASliceAcrossTwoSolidsReturnsTheirDistinctPerimetersInTargetOrder() {
        double[] lengths = await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from first in use(static () => Brep.CreateFromBox(new BoundingBox(0, 0, -1, 2, 3, 1)))
            from second in use(static () => Brep.CreateFromBox(new BoundingBox(5, 0, -1, 10, 7, 1)))
            let one = doc.Objects.AddBrep(first)
            let two = doc.Objects.AddBrep(second)
            from cuts in ObjectEdits.Sections(doc, new ObjectTarget.Ids([two, one]), Plane.WorldXY, nameof(Plane.WorldXY), new PlaneCut.Curves())
            select cuts.Map(static cut => Assert.IsAssignableFrom<Curve>(cut.Geometry).GetLength()).ToArray()));

        Assert.Equal(2, lengths.Length);
        Assert.Equal(24d, lengths[0], ModelGrid.Model.Absolute);
        Assert.Equal(10d, lengths[1], ModelGrid.Model.Absolute);
    }
}
