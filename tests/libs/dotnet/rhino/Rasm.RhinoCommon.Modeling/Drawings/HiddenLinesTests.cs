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
    public async Task AnInvalidClipAndAPlacementThatFlattensAreNamedByTheirSubject() {
        using ViewportInfo top = new();
        using LineCurve line = new(Point3d.Origin, new Point3d(6, 0, 0));
        DrawingSubject sound = new(line) { Clips = [Plane.WorldYZ] };
        await Assert.AllAsync<DrawingSubject>([sound with { Clips = [Plane.WorldYZ, Plane.Unset] }, sound with { Xform = Transform.PlanarProjection(Plane.WorldXY) }], async broken =>
            Assert.Equal(Some(1), (await Expect.FailReasonAsync(new HiddenLines(top).Run(ModelGrid.Model, [sound, broken]), RhinoReason.Invalid)).Index));
    }

    [Fact]
    public async Task CancellingBeforeDrawingProgressCompletesInterruptsTheRun() {
        using ViewportInfo top = new();
        using Brep box = new BoundingBox(0, 0, 1, 6, 4, 3).ToBrep();
        using CancellationTokenSource stop = CancellationTokenSource.CreateLinkedTokenSource(TestContext.Current.CancellationToken);
        Conditions conditions = new(ModelGrid.Model) { Progress = Some<IProgress<double>>(new DrawingCancellation(stop)) };
        Seq<DrawingSubject> subjects = toSeq(Range(0, 32)).Map(index => new DrawingSubject(box) { Xform = Transform.Translation(index * 3d, index % 4, 0d) }).Strict();
        WrappedErrorExpectedException failure = await Assert.ThrowsAsync<WrappedErrorExpectedException>(() =>
            new HiddenLines(top).Run(conditions, subjects).RunAsync(stop.Token).AsTask());
        Assert.Equal(Errors.Cancelled, failure.ToError());
    }

    [Theory]
    [InlineData(HiddenLineDrawingSegment.Visibility.Visible, SilhouetteType.NonSilhouetteTangent | SilhouetteType.SectionCut, false, true, LineKind.Cut)]
    [InlineData(HiddenLineDrawingSegment.Visibility.Hidden, SilhouetteType.SectionCut, false, false, LineKind.Hidden)]
    [InlineData(HiddenLineDrawingSegment.Visibility.Visible, SilhouetteType.MiscellaneousFeature, true, true, LineKind.Curve)]
    [InlineData(HiddenLineDrawingSegment.Visibility.Duplicate, SilhouetteType.SectionCut, false, false, null)]
    public void ALineThatShowsTwoThingsIsKnownByTheOneItsPenIsFor(HiddenLineDrawingSegment.Visibility visibility, SilhouetteType silhouette, bool wire, bool profile, LineKind? expected)
        => Assert.Equal(Optional(expected), new HiddenLine(null!, 0, "", 0, visibility, silhouette, ComponentIndex.Unset) { Wire = wire, SceneSilhouette = profile }.Kind);

    // --- [REVISIONS]

    [Fact]
    public async Task AnOccluderHidesWhatRunsBelowItAndRedrawsOnlyWhereItWasAndIsOnceMoved() {
        using ViewportInfo top = ViewportInfo.DefaultTop;
        using Brep box = new BoundingBox(2, -1, 1, 6, 1, 3).ToBrep();
        using LineCurve crossed = new(new Point3d(-6, 0, 0), new Point3d(6, 0, 0));
        using LineCurve apart = new(new Point3d(-6, 40, 0), new Point3d(6, 40, 0));
        Seq<DrawingSubject> lines = [new(crossed) { Name = "Joint" }, new(apart) { Name = "Joint" }];
        using HiddenLineShapes drawn = await RhinoHost.RunAsync(new HiddenLines(top) { HiddenCurves = true }
            .Run(ModelGrid.Model, new DrawingSubject(box) { Xform = Transform.Translation(-4, 0, 0) }.Cons(lines)));
        Curve kept = Assert.Single(Curves(drawn, 2, HiddenLineDrawingSegment.Visibility.Visible));
        Curve hidden = Assert.Single(Curves(drawn, 1, HiddenLineDrawingSegment.Visibility.Hidden));
        Point3d middle = drawn.WorldToDrawing * Point3d.Origin;
        Assert.Equal(4d, hidden.GetLength(), ModelGrid.Model.Absolute);
        RhinoHost.PointsClose(new Point3d(middle.X, middle.Y, 0d), hidden.PointAtNormalizedLength(0.5d), ModelGrid.Model.Absolute);

        using HiddenLineShapes moved = await RhinoHost.RunAsync(drawn.Updated(ModelGrid.Model,
            new DrawingSubject(box) { Xform = Transform.Translation(1, 0, 0) }.Cons(lines)));
        Assert.Equal(3d, Curves(moved, 1, HiddenLineDrawingSegment.Visibility.Hidden).Sum(static curve => curve.GetLength()), ModelGrid.Model.Absolute);
        Assert.Equal(9d, Curves(moved, 1, HiddenLineDrawingSegment.Visibility.Visible).Sum(static curve => curve.GetLength()), ModelGrid.Model.Absolute);
        Assert.Same(kept, Assert.Single(Curves(moved, 2, HiddenLineDrawingSegment.Visibility.Visible)));

        using HiddenLineShapes cleared = await RhinoHost.RunAsync(moved.Updated(ModelGrid.Model, lines));
        Assert.All(cleared.Lines, static line => Assert.Equal((Some(LineKind.Curve), "Joint"), (line.Kind, line.Name)));
        Assert.Equal(12d, Assert.Single(Curves(cleared, 0, HiddenLineDrawingSegment.Visibility.Visible)).GetLength(), ModelGrid.Model.Absolute);
        Assert.Same(kept, Assert.Single(Curves(cleared, 1, HiddenLineDrawingSegment.Visibility.Visible)));

        static Curve[] Curves(HiddenLineShapes shapes, int subject, HiddenLineDrawingSegment.Visibility visibility)
            => [.. shapes.Lines.Filter(line => line.Subject == subject && line.Visibility == visibility).Map(static line => line.Curve)];
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task AnEdgeTwoBricksShareBelongsToTheFirstOfThemAndIsOneLineAgainOnceItsCoverMovesAway(bool threaded) {
        using ViewportInfo top = ViewportInfo.DefaultTop;
        using Brep brick = new BoundingBox(0, 0, 0, 4, 2, 1).ToBrep();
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
