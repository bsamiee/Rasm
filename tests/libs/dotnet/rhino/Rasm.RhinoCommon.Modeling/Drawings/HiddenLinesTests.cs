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
        using Brep box = new Box(new BoundingBox(2, -1, 1, 6, 1, 3)).ToBrep();
        Assert.NotNull(box);
        using LineCurve line = new(new Point3d(-6, 0, 0), new Point3d(6, 0, 0));
        DrawingSubject occluder = new(box) { Xform = Transform.Translation(-4, 0, 0) };
        using HiddenLineShapes drawing = await RhinoHost.RunAsync(new HiddenLines(top) { HiddenCurves = true }
            .Run(ModelGrid.Model, [occluder, new DrawingSubject(line)]));
        int[] parts = [.. Enumerable.Range(0, drawing.Values.Count).Where(index => drawing.Lines[index].Subject == 1)];
        int hidden = Assert.Single(parts, index => drawing.Lines[index].Visibility is HiddenLineDrawingSegment.Visibility.Hidden);
        Assert.Equal(4d, drawing.Values[hidden].GetLength(), ModelGrid.Model.Absolute);
        Assert.Equal(8d, parts.Where(index => drawing.Lines[index].Visibility is HiddenLineDrawingSegment.Visibility.Visible)
            .Sum(index => drawing.Values[index].GetLength()), ModelGrid.Model.Absolute);
        _ = Assert.Single(parts.Select(index => drawing.Lines[index].Curve).Distinct());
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

    [Theory]
    [InlineData(HiddenLineDrawingSegment.Visibility.Visible, SilhouetteType.NonSilhouetteTangent | SilhouetteType.SectionCut, false, true, LineKind.Cut)]
    [InlineData(HiddenLineDrawingSegment.Visibility.Hidden, SilhouetteType.SectionCut, false, false, LineKind.Hidden)]
    [InlineData(HiddenLineDrawingSegment.Visibility.Visible, SilhouetteType.MiscellaneousFeature, true, true, LineKind.Curve)]
    [InlineData(HiddenLineDrawingSegment.Visibility.Visible, SilhouetteType.NonSilhouetteTangent, false, false, LineKind.Tangent)]
    [InlineData(HiddenLineDrawingSegment.Visibility.Visible, SilhouetteType.Tangent, false, true, LineKind.Profile)]
    [InlineData(HiddenLineDrawingSegment.Visibility.Visible, SilhouetteType.Tangent, false, false, LineKind.Edge)]
    [InlineData(HiddenLineDrawingSegment.Visibility.Duplicate, SilhouetteType.SectionCut, false, false, null)]
    public void ALineIsKnownByWhatItShows(HiddenLineDrawingSegment.Visibility visibility, SilhouetteType silhouette, bool wire, bool profile, LineKind? expected)
        => Assert.Equal(Optional(expected), new HiddenLine(0, "", 0, visibility, silhouette, ComponentIndex.Unset) { Wire = wire, SceneSilhouette = profile }.Kind);

    // --- [REVISIONS]

    [Fact]
    public async Task MovingAnOccluderRedrawsTheLinesItCrossesAndKeepsTheRest() {
        using ViewportInfo top = ViewportInfo.DefaultTop;
        using Brep box = new Box(new BoundingBox(2, -1, 1, 6, 1, 3)).ToBrep();
        using LineCurve crossed = new(new Point3d(-6, 0, 0), new Point3d(6, 0, 0));
        using LineCurve apart = new(new Point3d(-6, 40, 0), new Point3d(6, 40, 0));
        Seq<DrawingSubject> lines = [new(crossed) { Name = "Joint" }, new(apart) { Name = "Joint" }];
        using HiddenLineShapes drawn = await RhinoHost.RunAsync(new HiddenLines(top) { HiddenCurves = true }
            .Run(ModelGrid.Model, new DrawingSubject(box) { Xform = Transform.Translation(-4, 0, 0) }.Cons(lines)));
        Curve kept = Assert.Single(Curves(drawn, 2, HiddenLineDrawingSegment.Visibility.Visible));

        using HiddenLineShapes moved = await RhinoHost.RunAsync(drawn.Updated(ModelGrid.Model,
            new DrawingSubject(box) { Xform = Transform.Translation(1, 0, 0) }.Cons(lines)));
        Assert.Equal(3d, Curves(moved, 1, HiddenLineDrawingSegment.Visibility.Hidden).Sum(static curve => curve.GetLength()), ModelGrid.Model.Absolute);
        Assert.Equal(9d, Curves(moved, 1, HiddenLineDrawingSegment.Visibility.Visible).Sum(static curve => curve.GetLength()), ModelGrid.Model.Absolute);
        Assert.Same(kept, Assert.Single(Curves(moved, 2, HiddenLineDrawingSegment.Visibility.Visible)));

        using HiddenLineShapes cleared = await RhinoHost.RunAsync(moved.Updated(ModelGrid.Model, lines));
        Assert.All(cleared.Lines, static line => Assert.Equal((Some(LineKind.Curve), "Joint"), (line.Kind, line.Name)));
        Assert.Equal(12d, Curves(cleared, 0, HiddenLineDrawingSegment.Visibility.Visible).Sum(static curve => curve.GetLength()), ModelGrid.Model.Absolute);
        Assert.Same(kept, Assert.Single(Curves(cleared, 1, HiddenLineDrawingSegment.Visibility.Visible)));

        static Curve[] Curves(HiddenLineShapes shapes, int subject, HiddenLineDrawingSegment.Visibility visibility)
            => [.. shapes.Values.Zip(shapes.Lines).Filter(row => row.Second.Subject == subject && row.Second.Visibility == visibility).Map(static row => row.First)];
    }
}
