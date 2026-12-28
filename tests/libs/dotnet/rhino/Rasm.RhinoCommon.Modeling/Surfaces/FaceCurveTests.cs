using Rasm.RhinoCommon.Modeling.Surfaces;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Surfaces;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class FaceCurveTests {
    [Fact]
    public async Task APathRunsThroughTheFootOfEveryPointEvenOneBesideTheSurface() {
        using PlaneSurface surface = new(Plane.WorldXY, new Interval(0, 8), new Interval(0, 5));
        const double Beside = 0.01d;
        using Curve path = await RhinoHost.RunAsync(new FaceCurve.Through(new Point3d(0, 1, Beside), new Point3d(4, 4, Beside), new Point3d(8, 1, Beside)).Single(ModelGrid.Model, surface));
        Assert.True(path.ClosestPoint(new Point3d(4, 4, 0), out double at));
        RhinoHost.PointsClose(new Point3d(4, 4, 0), path.PointAt(at), ModelGrid.Model.Absolute);
    }

    [Fact]
    public async Task ATrimmedIsocurveKeepsBothSidesOfAHoleUnderItsOriginalStation() {
        using PolylineCurve border = new(new Rectangle3d(Plane.WorldXY, 12, 8).ToPolyline());
        using ArcCurve hole = new(new Circle(new Point3d(6, 4, 0), 2d));
        using Brep plate = Assert.Single(Brep.CreatePlanarBreps([border, hole], ModelGrid.Model.Absolute));
        BrepFace face = plate.Faces[0];
        Assert.True(face.ClosestPoint(new Point3d(2, 4, 0), out double clearU, out double clearV));
        Assert.True(face.ClosestPoint(new Point3d(6, 1, 0), out double lowerU, out double lowerV));
        Assert.True(face.ClosestPoint(new Point3d(6, 7, 0), out double upperU, out double upperV));
        (SurfaceDirection axis, Seq<double> stations) = double.Abs(lowerU - upperU) < double.Abs(lowerV - upperV)
            ? (SurfaceDirection.U, Seq(clearU, lowerU))
            : (SurfaceDirection.V, Seq(clearV, lowerV));
        using Shapes<Curve> sections = await RhinoHost.RunAsync(new FaceCurve.IsoCurves(axis, stations).Run(ModelGrid.Model, face));
        Assert.Equal(Seq(Seq(0), Seq(1), Seq(1)), sections.Sources);
        Seq<Point3d> middles = sections.Values.Map(static curve => curve.PointAtNormalizedLength(0.5d)).Strict();
        RhinoHost.PointsClose(new Point3d(2, 4, 0), middles[0], ModelGrid.Model.Absolute);
        Assert.Collection(middles.Tail.OrderBy(static middle => middle.Y),
            static lower => RhinoHost.PointsClose(new Point3d(6, 1, 0), lower, ModelGrid.Model.Absolute),
            static upper => RhinoHost.PointsClose(new Point3d(6, 7, 0), upper, ModelGrid.Model.Absolute));
    }

    [Fact]
    public async Task APullbackCoversOnlyTheStretchOfTheCurveAskedFor() {
        Plane frame = new(new Point3d(-3, 4, 7), Vector3d.YAxis, Vector3d.ZAxis);
        using PlaneSurface surface = new(frame, new Interval(-5, 12), new Interval(-7, 8));
        using LineCurve space = new(frame.PointAt(-2, 1), frame.PointAt(10, 5)) { Domain = new Interval(2, 10) };
        FaceCurve.Mapped pullback = new(space, SurfaceMapping.Pullback) { Domain = Some(new Interval(4, 8)) };
        using Curve uv = await RhinoHost.RunAsync(pullback.Single(ModelGrid.Model, surface));
        RhinoHost.PointsClose(new Point3d(1, 2, 0), uv.PointAtStart, ModelGrid.Model.Absolute);
        RhinoHost.PointsClose(new Point3d(7, 4, 0), uv.PointAtEnd, ModelGrid.Model.Absolute);
    }
}
