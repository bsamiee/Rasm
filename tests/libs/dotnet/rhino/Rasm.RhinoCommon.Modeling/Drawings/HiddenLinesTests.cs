using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Drawings;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Drawings;

// --- [FIXTURES] ------------------------------------------------------------------------

file sealed class DrawingCancellation(CancellationTokenSource source) : IProgress<double> {
    public void Report(double value) => Conversions.Present(value is < 1d, source).Iter(static token => token.Cancel());
}

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class HiddenLinesTests {
    [Fact]
    public async Task ATranslatedOccluderSplitsOneSourceLineIntoVisibleAndHiddenLengths() {
        using ViewportInfo top = new();
        using Brep box = Assert.IsType<Brep>(new BoundingBox(2, -1, 1, 6, 1, 3).ToBrep());
        using LineCurve line = new(new Point3d(-6, 0, 0), new Point3d(6, 0, 0));
        DrawingSubject occluder = new(box) { Xform = Transform.Translation(-4, 0, 0) };
        using HiddenLineShapes drawing = await RhinoHost.RunAsync(new HiddenLines(top) { HiddenCurves = true }.Run(ModelGrid.Model, [occluder, new DrawingSubject(line)]));
        Seq<HiddenLine> parts = drawing.Lines.Filter(static part => part.Subject is 1).Strict();
        Curve hidden = Assert.Single(parts, static part => part.Visibility is HiddenLineDrawingSegment.Visibility.Hidden).Curve;
        Point3d origin = drawing.WorldToDrawing * Point3d.Origin;
        Assert.Equal(4d, hidden.GetLength(), ModelGrid.Model.Absolute);
        Assert.Equal(8d, parts.Filter(static part => part.Visibility is HiddenLineDrawingSegment.Visibility.Visible).Sum(static part => part.Curve.GetLength()), ModelGrid.Model.Absolute);
        _ = Assert.Single(parts.Select(static part => part.Parent).Distinct());
        RhinoHost.PointsClose(new Point3d(origin.X, origin.Y, 0), hidden.PointAtNormalizedLength(0.5d), ModelGrid.Model.Absolute);
    }

    [Fact]
    public async Task AnInvalidClipOrPlacementIdentifiesItsSubject() {
        using ViewportInfo top = new();
        using LineCurve line = new(Point3d.Origin, new Point3d(6, 0, 0));
        DrawingSubject sound = new(line) { Clips = [Plane.WorldYZ] };
        await Assert.AllAsync<(DrawingSubject Broken, object Refused)>([
            (sound with { Clips = [Plane.WorldYZ, Plane.Unset] }, Plane.Unset), (sound with { Xform = Transform.Unset }, Transform.Unset),
        ], async row => {
            Fault<RhinoReason> fault = await Expect.FailReasonAsync(new HiddenLines(top).Run(ModelGrid.Model, [sound, row.Broken]), RhinoReason.Invalid);
            Assert.Equal(Some(1), fault.Index);
            Assert.Equal(row.Refused, fault.Subject);
        });
    }

    [Fact]
    public async Task CancellingBeforeDrawingProgressCompletesInterruptsTheRun() {
        using ViewportInfo top = new();
        using Brep box = Assert.IsType<Brep>(new BoundingBox(0, 0, 1, 6, 4, 3).ToBrep());
        using CancellationTokenSource stop = CancellationTokenSource.CreateLinkedTokenSource(TestContext.Current.CancellationToken);
        Conditions conditions = new(ModelGrid.Model) { Progress = Some<IProgress<double>>(new DrawingCancellation(stop)) };
        Seq<DrawingSubject> subjects = toSeq(Range(0, 32)).Map(index => new DrawingSubject(box) { Xform = Transform.Translation(index * 3d, index % 4, 0d) }).Strict();
        WrappedErrorExpectedException failure = await Assert.ThrowsAsync<WrappedErrorExpectedException>(() =>
            new HiddenLines(top).Run(conditions, subjects).RunAsync(stop.Token).AsTask());
        Assert.Equal(Errors.Cancelled, failure.ToError());
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task AnEdgeTwoBricksShareBelongsToTheFirstOfThemAndIsOneLineAgainOnceItsCoverMovesAway(bool threaded) {
        using ViewportInfo top = ViewportInfo.DefaultTop;
        using Brep brick = Assert.IsType<Brep>(new BoundingBox(0, 0, 0, 4, 2, 1).ToBrep());
        DrawingSubject right = new(brick) { Xform = Transform.Translation(4, 0, 0) };
        DrawingSubject left = new(brick);
        DrawingSubject cover = new(brick) { Xform = Transform.Translation(2, 1, 3) };
        await Assert.AllAsync<Seq<DrawingSubject>>([[right, left, cover], [left, right, cover]], async wall => {
            using HiddenLineShapes drawn = await RhinoHost.RunAsync(new HiddenLines(top) { Threaded = threaded }.Run(ModelGrid.Model, wall));
            Shared(drawn, length: 1d);
            using HiddenLineShapes cleared = await RhinoHost.RunAsync(drawn.Updated(ModelGrid.Model, [wall[0], wall[1], cover with { Xform = Transform.Translation(40, 0, 3) }]));
            Shared(cleared, length: 2d);
        });

        static void Shared(HiddenLineShapes shapes, double length) {
            double seam = (shapes.WorldToDrawing * new Point3d(4, 0, 1)).X;
            HiddenLine line = Assert.Single(shapes.Lines, drawn => drawn.Visibility is HiddenLineDrawingSegment.Visibility.Visible
                && Seq(drawn.Curve.PointAtStart, drawn.Curve.PointAtEnd).ForAll(end => double.Abs(end.X - seam) <= ModelGrid.Model.Absolute));
            Assert.Equal(0, line.Subject);
            Assert.Equal(length, line.Curve.GetLength(), ModelGrid.Model.Absolute);
        }
    }
}
