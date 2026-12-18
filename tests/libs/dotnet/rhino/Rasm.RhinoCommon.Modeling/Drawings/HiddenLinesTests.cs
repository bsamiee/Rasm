using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Drawings;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Drawings;

// --- [SERVICES] ------------------------------------------------------------------------

file sealed class DrawingCancellation(CancellationTokenSource source) : IProgress<double> {
    public void Report(double value) => Conversions.Present(value is < 1d, source).Iter(static token => token.Cancel());
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class HiddenLinesTests {

    // --- [SUBJECTS]

    [Fact]
    public async Task ATranslatedOccluderSplitsOneSourceLineIntoVisibleAndHiddenLengths() {
        using ViewportInfo top = new();
        using Brep box = new Box(new BoundingBox(2, -1, 1, 6, 1, 3)).ToBrep();
        Assert.NotNull(box);
        using LineCurve line = new(new Point3d(-6, 0, 0), new Point3d(6, 0, 0));
        DrawingSubject occluder = new(box) { Xform = Transform.Translation(-4, 0, 0) };
        using HiddenLineShapes drawing = await RhinoHost.RunAsync(new HiddenLines(top) { HiddenCurves = true }
            .Run(ModelGrid.Model, [occluder, new DrawingSubject(line)]));
        int[] parts = [.. Enumerable.Range(0, drawing.Values.Count).Where(index => drawing.Lines[index].Subject == Some(1))];
        int hidden = Assert.Single(parts, index => drawing.Lines[index].Visibility is HiddenLineDrawingSegment.Visibility.Hidden);
        Assert.Equal(4d, drawing.Values[hidden].GetLength(), ModelGrid.Model.Absolute);
        Assert.Equal(8d, parts.Where(index => drawing.Lines[index].Visibility is HiddenLineDrawingSegment.Visibility.Visible)
            .Sum(index => drawing.Values[index].GetLength()), ModelGrid.Model.Absolute);
        Assert.Contains(Assert.Single(parts.Select(index => drawing.Parents[index]).Distinct()), drawing.Partitions.Keys);
        Point3d middle = drawing.Values[hidden].PointAtNormalizedLength(0.5d);
        Point3d origin = drawing.WorldToDrawing * Point3d.Origin;
        RhinoHost.PointsClose(new Point3d(origin.X, origin.Y, 0), middle, ModelGrid.Model.Absolute);
    }

    [Fact]
    public async Task ARepeatedClipDoesNotShiftTheFaultPastTheDistinctPlaneTable() {
        using ViewportInfo top = new();
        using LineCurve line = new(Point3d.Origin, new Point3d(6, 0, 0));
        DrawingSubject first = new(line) { Clips = [Plane.WorldYZ] };
        DrawingSubject second = new(line) { Clips = [Plane.WorldYZ, Plane.Unset] };
        Fault<RhinoReason> fault = await Expect.FailReasonAsync(new HiddenLines(top).Run(ModelGrid.Model, [first, second]), RhinoReason.Invalid);
        Assert.Equal(Some(1), fault.Index);
        Assert.Equal(Plane.Unset, Assert.IsType<Plane>(fault.Subject));
    }

    [Fact]
    public async Task AnInvalidPlacementIdentifiesItsSubjectBeforeFramingTheDrawing() {
        using ViewportInfo top = new();
        using Brep box = new Box(new BoundingBox(0d, 0d, 1d, 6d, 4d, 3d)).ToBrep();
        Assert.NotNull(box);
        Seq<DrawingSubject> subjects = [new(box), new(box) { Xform = Transform.Unset }];
        Fault<RhinoReason> fault = await Expect.FailReasonAsync(new HiddenLines(top).Run(ModelGrid.Model, subjects), RhinoReason.Invalid);
        Assert.Equal(Some(1), fault.Index);
        Assert.Equal(Transform.Unset, Assert.IsType<Transform>(fault.Subject));
    }

    // --- [CANCELLATION]

    [Fact]
    public async Task CancellingBeforeDrawingProgressCompletesInterruptsTheRun() {
        using ViewportInfo top = new();
        using Brep box = new Box(new BoundingBox(0d, 0d, 1d, 6d, 4d, 3d)).ToBrep();
        Assert.NotNull(box);
        using CancellationTokenSource progress = new();
        using CancellationTokenSource stop = CancellationTokenSource.CreateLinkedTokenSource(TestContext.Current.CancellationToken, progress.Token);
        Conditions conditions = new(ModelGrid.Model) { Progress = Some<IProgress<double>>(new DrawingCancellation(progress)) };
        Seq<DrawingSubject> subjects = toSeq(Enumerable.Range(0, 32).Select(index => new DrawingSubject(box) {
            Xform = Transform.Translation(index * 3d, index % 4, 0d),
        })).Strict();

        WrappedErrorExpectedException failure = await Assert.ThrowsAsync<WrappedErrorExpectedException>(() =>
            new HiddenLines(top).Run(conditions, subjects).RunAsync(stop.Token).AsTask());
        Assert.Equal(Errors.Cancelled, failure.ToError());
        Assert.True(progress.IsCancellationRequested);
    }
}
