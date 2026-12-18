using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Surfaces;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Surfaces;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class FaceCurveTests {

    // --- [FITTING]

    [Fact]
    public async Task ARefinementWithNoAnchorsReportsThatTheSurfaceSolverDeclined() {
        using PlaneSurface surface = new(Plane.WorldXY, new Interval(0, 8), new Interval(0, 5));
        FaceCurve.Fitted path = new([]) { Refinement = Some((4, 1, 0d)) };
        _ = await Expect.FailReasonAsync(path.Run(ModelGrid.Model, surface), RhinoReason.Declined);
    }

    // --- [ISOCURVES]

    [Fact]
    public async Task ATrimmedIsocurveKeepsBothSidesOfAHoleUnderItsOriginalStation() {
        using PolylineCurve border = new(new Rectangle3d(Plane.WorldXY, 12, 8).ToPolyline());
        using ArcCurve hole = new(new Circle(new Point3d(6, 4, 0), 2d));
        using Brep plate = Assert.Single(Brep.CreatePlanarBreps([border, hole], ModelGrid.Model.Absolute));
        BrepFace face = plate.Faces[0];
        Assert.True(face.ClosestPoint(new Point3d(6, 1, 0), out double u, out double v));
        Assert.True(face.ClosestPoint(new Point3d(6, 7, 0), out double upperU, out double upperV));
        Assert.True(face.ClosestPoint(new Point3d(2, 4, 0), out double clearU, out double clearV));
        SurfaceDirection axis = double.Abs(u - upperU) < double.Abs(v - upperV) ? SurfaceDirection.U : SurfaceDirection.V;
        Seq<double> stations = axis == SurfaceDirection.U ? [clearU, u] : [clearV, v];
        using Shapes<Curve> sections = await RhinoHost.RunAsync(new FaceCurve.IsoCurves(axis, stations).Run(ModelGrid.Model, face));
        Assert.Equal(Seq(Seq(0), Seq(1), Seq(1)), sections.Sources);
        RhinoHost.PointsClose(new Point3d(2, 4, 0), sections.Values[0].PointAtNormalizedLength(0.5d), ModelGrid.Model.Absolute);
        Assert.Collection(sections.Values.Tail.OrderBy(static curve => curve.PointAtNormalizedLength(0.5d).Y),
            static lower => RhinoHost.PointsClose(new Point3d(6, 1, 0), lower.PointAtNormalizedLength(0.5d), ModelGrid.Model.Absolute),
            static upper => RhinoHost.PointsClose(new Point3d(6, 7, 0), upper.PointAtNormalizedLength(0.5d), ModelGrid.Model.Absolute));
    }

    // --- [PULLBACK]

    [Fact]
    public Task PullbackUsesTheRequestedSubdomainInATiltedFrame()
        => Gen.Int[1, 3].Select(Gen.Int[5, 7]).SampleAsync(static async (start, end) => {
            Plane frame = new(new Point3d(-3, 4, 7), Vector3d.YAxis, Vector3d.ZAxis);
            using PlaneSurface surface = new(frame, new Interval(-5, 12), new Interval(-7, 8));
            Interval domain = new(2, 10);
            using LineCurve space = new(frame.PointAt(-2, 1), frame.PointAt(10, 5)) { Domain = domain };
            FaceCurve.Pullback pullback = new(space) { Domain = Some(new Interval(domain.T0 + start, domain.T0 + end)) };
            using Curve uv = await RhinoHost.RunAsync(pullback.Run(ModelGrid.Model, surface).Bind(static made => made.Only));
            RhinoHost.PointsClose(new Point3d(-2d + 12d * start / domain.Length, 1d + 4d * start / domain.Length, 0d), uv.PointAtStart, ModelGrid.Model.Absolute);
            RhinoHost.PointsClose(new Point3d(-2d + 12d * end / domain.Length, 1d + 4d * end / domain.Length, 0d), uv.PointAtEnd, ModelGrid.Model.Absolute);
        }, iter: 12);
}
