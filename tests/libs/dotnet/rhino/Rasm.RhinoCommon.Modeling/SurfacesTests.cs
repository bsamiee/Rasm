using System.Globalization;
using CsCheck;
using MathNet.Numerics.LinearAlgebra;
using Rasm.Geometry;
using Rasm.RhinoCommon.Modeling.Curves;
using Rasm.RhinoCommon.Modeling.Surfaces;
using Rhino;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class SurfacesTests {

    // --- [GRIDS]

    [Theory]
    [InlineData(0, 4)]
    [InlineData(1, 4)]
    [InlineData(2, 2)]
    [InlineData(3, 7)]
    public void PointGridRequiresAtLeastTwoCompleteRowsAndColumns(int uCount, int count) {
        Assert.False(PointGrid.TryCreate(toSeq(Enumerable.Repeat(Point3d.Origin, count)), uCount, out _, out Fault<RhinoReason>? fault));
        Assert.Equal(RhinoReason.OutOfRange, Assert.IsType<Fault<RhinoReason>>(fault).Reason);
    }

    [Theory]
    [InlineData(2, 2)]
    [InlineData(2, 3)]
    [InlineData(3, 2)]
    public void CompleteRectangularPointGridsPreserveBothDimensions(int uCount, int vCount) {
        Seq<Point3d> points = toSeq(Enumerable.Range(0, uCount * vCount).Select(static i => new Point3d(i, -i, 2d * i))).Strict();
        Assert.True(PointGrid.TryCreate(points, uCount, out PointGrid? grid, out _));
        PointGrid valid = Assert.IsType<PointGrid>(grid);
        Assert.Equal((uCount, vCount, points), (valid.UCount, valid.VCount, valid.Points));
    }

    [Theory]
    [InlineData(5)]
    [InlineData(7)]
    public void HermiteGridRequiresExactlyOneStationPerParameterPair(int count) {
        AscendingParameters u = AscendingParameters.Validated([-1d, 2d]).ThrowIfFail();
        AscendingParameters v = AscendingParameters.Validated([0d, 1d, 4d]).ThrowIfFail();
        Assert.False(HermiteGrid.TryCreate(u, v, toSeq(Enumerable.Repeat((Point3d.Origin, Vector3d.XAxis, Vector3d.YAxis, Vector3d.Zero), count)), out _, out Fault<RhinoReason>? fault));
        Assert.Equal(RhinoReason.OutOfRange, Assert.IsType<Fault<RhinoReason>>(fault).Reason);
    }

    // --- [JETS]

    [Theory]
    [InlineData(1, 0, 10d)]
    [InlineData(0, 1, 1d)]
    [InlineData(2, 0, 20d)]
    [InlineData(1, 1, 11d)]
    [InlineData(0, 2, 2d)]
    [InlineData(3, 0, 30d)]
    [InlineData(2, 1, 21d)]
    [InlineData(1, 2, 12d)]
    [InlineData(0, 3, 3d)]
    public void JetFindsEachMixedPartialAtItsTriangularIndex(int du, int dv, double expected)
        => Assert.Equal(Some(new Vector3d(expected, 0d, 0d)), IndexedJet().Partial(du, dv));

    [Theory]
    [InlineData(0, 0)]
    [InlineData(-1, 1)]
    [InlineData(1, -1)]
    [InlineData(3, 1)]
    [InlineData(0, 4)]
    [InlineData(int.MaxValue, int.MaxValue)]
    public void JetHasNoDerivativeOfZeroNegativeOrUnsampledOrder(int du, int dv)
        => Assert.True(IndexedJet().Partial(du, dv).IsNone);

    [Fact]
    public async Task HermiteSurfaceReproducesTheQuadraticPointTangentsAndMixedPartialsBetweenStations() {
        AscendingParameters u = AscendingParameters.Validated([-1d, 2d]).ThrowIfFail();
        AscendingParameters v = AscendingParameters.Validated([-2d, 0d, 3d]).ThrowIfFail();
        Seq<(Point3d Point, Vector3d UTangent, Vector3d VTangent, Vector3d Twist)> stations =
            (from x in u.Values from y in v.Values select (Point: Quadratic(x, y), UTangent: new Vector3d(1d, 0d, (4d * x) + (3d * y)), VTangent: new Vector3d(0d, 1d, (3d * x) + (10d * y)), Twist: new Vector3d(0d, 0d, 3d))).Strict();
        Assert.True(HermiteGrid.TryCreate(u, v, stations, out HermiteGrid? grid, out _));
        using NurbsSurface surface = await RhinoHost.RunAsync(SurfaceConstruction.Hermite(Assert.IsType<HermiteGrid>(grid)));
        Assert.True(surface.IsValidWithLog(out string log), log);
        SurfaceJet jet = await RhinoHost.RunAsync(SurfaceEvaluation.Jet(surface, new Point2d(0.5, 1.25), 3));
        Assert.InRange(jet.Point.DistanceTo(new Point3d(0.5, 1.25, 10.1875)), 0d, ModelGrid.Model.Absolute);
        AssertPartial(jet, 1, 0, new Vector3d(1d, 0d, 5.75));
        AssertPartial(jet, 0, 1, new Vector3d(0d, 1d, 14d));
        AssertPartial(jet, 2, 0, new Vector3d(0d, 0d, 4d));
        AssertPartial(jet, 1, 1, new Vector3d(0d, 0d, 3d));
        AssertPartial(jet, 0, 2, new Vector3d(0d, 0d, 10d));
        Assert.All(Enumerable.Range(0, 4), dv => AssertPartial(jet, 3 - dv, dv, Vector3d.Zero));
        Vector3d normal = new(-5.75, -14d, 1d);
        Assert.InRange((jet.Normal - (normal / normal.Length)).Length, 0d, RhinoMath.SqrtEpsilon);
    }

    [Theory]
    [InlineData(-0.001, 1d)]
    [InlineData(1.001, 1d)]
    [InlineData(0.5, -0.001)]
    [InlineData(0.5, 2.001)]
    public async Task JetRejectsCoordinatesOutsideEitherIndependentDomain(double u, double v) {
        using PlaneSurface plane = new(Plane.WorldXY, new Interval(0d, 1d), new Interval(0d, 2d));
        Assert.Equal(RhinoReason.OutOfRange, (await SurfaceEvaluation.Jet(plane, new Point2d(u, v), 1).RequireFailureAsync()).Single<Fault<RhinoReason>>().Reason);
    }

    // --- [ISOCURVES]

    [Fact]
    public async Task IsoCurvesVaryOnlyTheOtherParameterInAnAsymmetricPlane() {
        Plane frame = new(new Point3d(2d, 3d, 4d), Vector3d.YAxis, Vector3d.ZAxis);
        using PlaneSurface plane = new(frame, new Interval(-3d, 5d), new Interval(-2d, 7d));
        using Curve constantU = Assert.Single(await RhinoHost.RunAsync(SurfaceEvaluation.IsoCurves(plane, SurfaceDirection.U, 2d)));
        using Curve constantV = Assert.Single(await RhinoHost.RunAsync(SurfaceEvaluation.IsoCurves(plane, SurfaceDirection.V, -1d)));
        Assert.Equal(9d, constantU.GetLength(), ModelGrid.Model.Absolute);
        Assert.Equal(8d, constantV.GetLength(), ModelGrid.Model.Absolute);
        Assert.InRange(constantU.PointAtStart.DistanceTo(frame.PointAt(2d, -2d)), 0d, ModelGrid.Model.Absolute);
        Assert.InRange(constantU.PointAtEnd.DistanceTo(frame.PointAt(2d, 7d)), 0d, ModelGrid.Model.Absolute);
        Assert.InRange(constantV.PointAtStart.DistanceTo(frame.PointAt(-3d, -1d)), 0d, ModelGrid.Model.Absolute);
        Assert.InRange(constantV.PointAtEnd.DistanceTo(frame.PointAt(5d, -1d)), 0d, ModelGrid.Model.Absolute);
    }

    // --- [CURVATURE]

    [Fact]
    public async Task TrimmedFaceSamplingKeepsInteriorCurvatureAndRejectsExteriorStationsWithoutShiftingIndices() {
        using ArcCurve boundary = new(new Circle(4d));
        using Brep disk = Brep.CreateTrimmedPlane(Plane.WorldXY, boundary);
        BrepFace face = disk.Faces[0];
        Assert.True(face.ClosestPoint(Point3d.Origin, out double u, out double v));
        Assert.True(face.ClosestPoint(new Point3d(3.5, 3.5, 0d), out double outsideU, out double outsideV));
        Assert.Equal(PointFaceRelation.Interior, face.IsPointOnFace(u, v, ModelGrid.Model.Absolute));
        Assert.Equal(PointFaceRelation.Exterior, face.IsPointOnFace(outsideU, outsideV, ModelGrid.Model.Absolute));
        Seq<Option<SurfaceCurvature>> sampled = await RhinoHost.RunAsync(new CurvatureSource.OnSurface(face, [new Point2d(u, v), new Point2d(outsideU, outsideV)]).Sample(ModelGrid.Model));
        Assert.Equal(2, sampled.Count);
        Assert.True(sampled[0].IsSome);
        sampled[0].IfSome(static held => {
            using SurfaceCurvature curvature = held;
            Assert.Equal(0d, curvature.Gaussian, RhinoMath.SqrtEpsilon);
            Assert.Equal(0d, curvature.Mean, RhinoMath.SqrtEpsilon);
        });
        Assert.True(sampled[1].IsNone);
    }

    [Fact]
    public async Task UntrimmedSphereSamplingRetainsASingularStationAsNone() {
        const double Radius = 4d;
        using RevSurface sphere = new Sphere(new Point3d(3d, -5d, 2d), Radius).ToRevSurface();
        Point2d equator = new(sphere.Domain(0).Mid, sphere.Domain(1).Mid);
        Point2d pole = new(sphere.Domain(0).Mid, sphere.Domain(1).T0);
        Assert.False(sphere.IsAtSingularity(equator.X, equator.Y, exact: false));
        Assert.True(sphere.IsAtSingularity(pole.X, pole.Y, exact: false));
        Seq<Option<SurfaceCurvature>> sampled = await RhinoHost.RunAsync(new CurvatureSource.OnSurface(sphere, [pole, equator]).Sample(ModelGrid.Model));
        Assert.Collection(sampled, static singular => Assert.True(singular.IsNone), static regular => {
            using SurfaceCurvature curvature = Assert.Single(regular.ToSeq());
            Assert.Equal(1d / (Radius * Radius), curvature.Gaussian, RhinoMath.SqrtEpsilon);
            Assert.Equal(1d / Radius, Math.Abs(curvature.Mean), RhinoMath.SqrtEpsilon);
        });
    }

    [Fact]
    public async Task ApproximatedMeshCurvatureMatchesTheSignedMeanAndGaussianCurvatureOfAnOutwardSphere() {
        const double Radius = 6d;
        using Mesh mesh = Mesh.CreateFromSphere(new Sphere(Point3d.Origin, Radius), 48, 48);
        Assert.False(mesh.HasPrincipalCurvatures);
        Assert.Equal(1, mesh.SolidOrientation());
        Seq<Option<SurfaceCurvature>> sampled = await RhinoHost.RunAsync(new CurvatureSource.OnMesh(mesh).Sample(ModelGrid.Model));
        try {
            Assert.True(mesh.ComputeCurvatureApproximation((int)CurvatureStyle.MeanCurvature, out double[] approximatedMeans));
            Assert.Equal(mesh.Vertices.Count, sampled.Count);
            Seq<int> equatorial = toSeq(Enumerable.Range(0, mesh.Vertices.Count).Where(index => Math.Abs(mesh.Vertices[index].Z) < ModelGrid.Model.Absolute)).Strict();
            Assert.NotEmpty(equatorial);
            Assert.All(equatorial, index => {
                Assert.True(sampled[index].IsSome);
                sampled[index].IfSome(curvature => {
                    Assert.Equal(1d / (Radius * Radius), curvature.Gaussian, 0.05 / (Radius * Radius));
                    Assert.Equal(1d / Radius, Math.Abs(curvature.Mean), 0.05 / Radius);
                    Assert.Equal(-approximatedMeans[index], curvature.Mean, 0.05 / Radius);
                });
            });
        } finally {
            sampled.Iter(static option => option.IfSome(static curvature => curvature.Dispose()));
        }
    }

    // --- [UNROLLING]

    [Fact]
    public async Task JoinedUnrollReportsTheMissingActiveDocumentBeforeEnteringRhino() {
        Assert.True(await RhinoHost.RunAsync(IO.lift(static () => RhinoDoc.ActiveDoc is null).OnUiThread()));
        using PlaneSurface plane = new(Plane.WorldXY, new Interval(0d, 8d), new Interval(0d, 5d));
        Fault<RhinoReason> fault = (await RhinoHost.RunSafeAsync(Flattening.Unroll(ModelGrid.Model, plane, None, [], [], [])))
            .RequireFailure().Single<Fault<RhinoReason>>();
        Assert.Equal(RhinoReason.Missing, fault.Reason);
    }

    [Fact]
    public async Task ExplodedUnrollKeepsAreaAndFollowingPointsWithoutAnActiveDocument() {
        Assert.True(await RhinoHost.RunAsync(IO.lift(static () => RhinoDoc.ActiveDoc is null).OnUiThread()));
        using PlaneSurface plane = new(Plane.WorldXY, new Interval(0d, 8d), new Interval(0d, 5d));
        UnrollResult unfolded = await RhinoHost.RunAsync(Flattening.Unroll(ModelGrid.Model, plane, Some(0d), [], [new Point3d(2d, 3d, 0d)], []));
        using Brep panel = Assert.Single(unfolded.Flat);
        Assert.Equal(40d, panel.GetArea(), ModelGrid.Model.Absolute);
        Assert.Single(unfolded.Points);
    }

    // --- [LOWERINGS]

    [Fact]
    public Task HyperboloidSatisfiesItsImplicitEquationAfterRigidPlacement()
        => ModelGrid.Size.Select(ModelGrid.Size, ModelGrid.Offset, ModelGrid.Turn).SampleAsync(static async (waist, axial, offset, turn) => {
            Transform frameTransform = Transform.Translation(offset) * Transform.Rotation(turn.Angle, turn.Axis, Point3d.Origin);
            Plane frame = new(frameTransform * Point3d.Origin, frameTransform * Vector3d.XAxis, frameTransform * Vector3d.YAxis);
            using RevSurface surface = await RhinoHost.RunAsync(SurfaceConstruction.Hyperboloid(frame, waist, axial, new Interval(-2d, 3d)));
            Assert.True(surface.IsValidWithLog(out string log), log);
            Assert.All(from u in Seq(0d, 0.3, 0.8, 1d) from v in Seq(0d, 0.25, 0.4, 1d) select surface.PointAt(surface.Domain(0).ParameterAt(u), surface.Domain(1).ParameterAt(v)), point => {
                Vector3d local = point - frame.Origin;
                double z = local * frame.ZAxis;
                Vector3d radial = local - (z * frame.ZAxis);
                Assert.Equal(1d, (radial.SquareLength / (waist * waist)) - (z * z / (axial * axial)), RhinoMath.SqrtEpsilon);
                Assert.InRange(z, (-2d * axial) - ModelGrid.Model.Absolute, (3d * axial) + ModelGrid.Model.Absolute);
            });
        });

    [Fact]
    public async Task RationalPolynomialLoweringPreservesAnAsymmetricPowerPatchOnItsOriginalDomain() {
        Matrix<double> x = Matrix<double>.Build.DenseOfRowArrays([0d, 0d], [2d, 1d], [0d, 0d]);
        Matrix<double> y = Matrix<double>.Build.DenseOfRowArrays([0d, 3d], [0d, 0d], [0d, 0d]);
        Matrix<double> z = Matrix<double>.Build.DenseOfRowArrays([0d, 1d], [0d, 0d], [1d, 0d]);
        Matrix<double> w = Matrix<double>.Build.DenseOfRowArrays([1d, 0.1], [0.25, 0d], [0d, 0d]);
        PolynomialPatch patch = new(HomogeneousGrid.Validated(x, y, z, w).ThrowIfFail(), ParameterSpan.Validated(-1d, 2d).ThrowIfFail(), ParameterSpan.Validated(1d, 5d).ThrowIfFail());
        Plane frame = new(new Point3d(3d, 7d, -2d), Vector3d.YAxis, Vector3d.ZAxis);
        using NurbsSurface surface = await RhinoHost.RunAsync(patch.ToNurbs(frame));
        Assert.True(surface.IsValidWithLog(out string log), log);
        Assert.True(surface.IsRational);
        Assert.Equal(new Interval(-1d, 2d), surface.Domain(0));
        Assert.Equal(new Interval(1d, 5d), surface.Domain(1));
        Assert.Equal((2, 1), (surface.Degree(0), surface.Degree(1)));
        Assert.All(from u in Seq(-1d, 0.25, 2d) from v in Seq(1d, 3.25, 5d) select (u, v), station => {
            (double u, double v) = station;
            double weight = 1d + (0.25 * u) + (0.1 * v);
            Point3d expected = frame.PointAt(((2d * u) + (u * v)) / weight, 3d * v / weight, ((u * u) + v) / weight);
            Assert.InRange(surface.PointAt(u, v).DistanceTo(expected), 0d, ModelGrid.Model.Absolute);
        });
    }

    // --- [GEOMETRY]

    private static SurfaceJet IndexedJet() => new(Point3d.Origin, Vector3d.ZAxis, [[new(10d, 0d, 0d), new(1d, 0d, 0d)], [new(20d, 0d, 0d), new(11d, 0d, 0d), new(2d, 0d, 0d)], [new(30d, 0d, 0d), new(21d, 0d, 0d), new(12d, 0d, 0d), new(3d, 0d, 0d)]]);

    private static Point3d Quadratic(double u, double v) => new(u, v, (2d * u * u) + (3d * u * v) + (5d * v * v));

    private static void AssertPartial(SurfaceJet jet, int du, int dv, Vector3d expected)
        => jet.Partial(du, dv).Match(Some: actual => Assert.InRange((actual - expected).Length, 0d, RhinoMath.SqrtEpsilon), None: () => Assert.Fail(string.Create(CultureInfo.InvariantCulture, $"missing partial ({du}, {dv})")));
}
