using CsCheck;
using MathNet.Numerics.LinearAlgebra;
using Rasm.Geometry;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Analysis;
using Rasm.RhinoCommon.Modeling.Deformation;
using Rasm.RhinoCommon.Modeling.Meshes;
using Rasm.RhinoCommon.Modeling.Surfaces;
using Rhino;
using Rhino.ApplicationSettings;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests;

public sealed class SurfacesTests {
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
    [InlineData(5)]
    [InlineData(7)]
    public void HermiteGridRequiresExactlyOneStationPerParameterPair(int count) {
        Assert.False(HermiteGrid.TryCreate(
            [-1d, 2d], [0d, 1d, 4d], toSeq(Enumerable.Repeat((Point3d.Origin, Vector3d.XAxis, Vector3d.YAxis, Vector3d.Zero), count)), out _, out Fault<RhinoReason>? fault));
        Assert.Equal(RhinoReason.OutOfRange, Assert.IsType<Fault<RhinoReason>>(fault).Reason);
    }

    [Fact]
    public async Task HermiteSurfaceReproducesTheQuadraticPointTangentsAndMixedPartialsBetweenStations() {
        Seq<double> u = [-1d, 2d];
        Seq<double> v = [-2d, 0d, 3d];
        Seq<(Point3d Point, Vector3d UTangent, Vector3d VTangent, Vector3d Twist)> stations = (
            from x in u
            from y in v
            select (
                Point: new Point3d(x, y, 2d * x * x + 3d * x * y + 5d * y * y),
                UTangent: new Vector3d(1d, 0d, 4d * x + 3d * y),
                VTangent: new Vector3d(0d, 1d, 3d * x + 10d * y),
                Twist: new Vector3d(0d, 0d, 3d))).Strict();
        HermiteGrid grid = HermiteGrid.Validated(u, v, stations).ThrowIfFail();
        using Surface surface = await RhinoHost.RunAsync(new SurfaceForm.Hermite(grid).Run(ModelGrid.Model, Plane.WorldXY).Bind(static made => made.Only));
        Assert.True(surface.IsValidWithLog(out string log), log);
        SurfacePoint jet = surface.At(new Point2d(0.5, 1.25), 3).ThrowIfFail();
        Assert.InRange(jet.Point.DistanceTo(new Point3d(0.5, 1.25, 10.1875)), 0d, ModelGrid.Model.Absolute);
        Assert.All(Seq(
            (U: 1, V: 0, Expected: new Vector3d(1, 0, 5.75)),
            (U: 0, V: 1, Expected: new Vector3d(0, 1, 14)),
            (U: 2, V: 0, Expected: new Vector3d(0, 0, 4)),
            (U: 1, V: 1, Expected: new Vector3d(0, 0, 3)),
            (U: 0, V: 2, Expected: new Vector3d(0, 0, 10))),
            row => Assert.InRange((Assert.Single(jet.Partial(row.U, row.V).ToSeq()) - row.Expected).Length, 0d, RhinoMath.SqrtEpsilon));
        Vector3d normal = new(-5.75, -14d, 1d);
        Assert.InRange((jet.Normal - normal / normal.Length).Length, 0d, RhinoMath.SqrtEpsilon);
    }

    [Theory]
    [InlineData(-0.001, 1d)]
    [InlineData(1.001, 1d)]
    [InlineData(0.5, -0.001)]
    [InlineData(0.5, 2.001)]
    public void JetRejectsCoordinatesOutsideEitherIndependentDomain(double u, double v) {
        using PlaneSurface plane = new(Plane.WorldXY, new Interval(0d, 1d), new Interval(0d, 2d));
        Assert.Equal(RhinoReason.OutOfRange, plane.At(new Point2d(u, v), 1).RequireFailure().Single<Fault<RhinoReason>>().Reason);
    }

    [Fact]
    public async Task IsoCurvesVaryOnlyTheOtherParameterInAnAsymmetricPlane() {
        Plane frame = new(new Point3d(2d, 3d, 4d), Vector3d.YAxis, Vector3d.ZAxis);
        using PlaneSurface plane = new(frame, new Interval(-3d, 5d), new Interval(-2d, 7d));
        using Curve constantU = await RhinoHost.RunAsync(new FaceCurve.IsoCurves(SurfaceDirection.U, [2d]).Run(ModelGrid.Model, plane).Bind(static made => made.Only));
        using Curve constantV = await RhinoHost.RunAsync(new FaceCurve.IsoCurves(SurfaceDirection.V, [-1d]).Run(ModelGrid.Model, plane).Bind(static made => made.Only));
        Assert.Equal(9d, constantU.GetLength(), ModelGrid.Model.Absolute);
        Assert.Equal(8d, constantV.GetLength(), ModelGrid.Model.Absolute);
        Assert.InRange(constantU.PointAtStart.DistanceTo(frame.PointAt(2d, -2d)), 0d, ModelGrid.Model.Absolute);
        Assert.InRange(constantU.PointAtEnd.DistanceTo(frame.PointAt(2d, 7d)), 0d, ModelGrid.Model.Absolute);
        Assert.InRange(constantV.PointAtStart.DistanceTo(frame.PointAt(-3d, -1d)), 0d, ModelGrid.Model.Absolute);
        Assert.InRange(constantV.PointAtEnd.DistanceTo(frame.PointAt(5d, -1d)), 0d, ModelGrid.Model.Absolute);
    }

    [Fact]
    public async Task TrimmedFaceSamplingKeepsInteriorCurvatureAndRejectsExteriorStationsWithoutShiftingIndices() {
        using ArcCurve boundary = new(new Circle(4d));
        using Brep? trimmed = Brep.CreateTrimmedPlane(Plane.WorldXY, boundary);
        BrepFace face = Assert.IsType<Brep>(trimmed).Faces[0];
        Assert.True(face.ClosestPoint(Point3d.Origin, out double u, out double v));
        Assert.True(face.ClosestPoint(new Point3d(3.5, 3.5, 0d), out double outsideU, out double outsideV));
        Seq<Option<SurfaceCurvature>> sampled =
            await RhinoHost.RunAsync(new CurvatureSubject.OnSurface(face, [new Point2d(u, v), new Point2d(outsideU, outsideV)]).Run(ModelGrid.Model));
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
        using RevSurface? revolved = new Sphere(new Point3d(3d, -5d, 2d), Radius).ToRevSurface();
        RevSurface sphere = Assert.IsType<RevSurface>(revolved);
        Point2d equator = new(sphere.Domain(0).Mid, sphere.Domain(1).Mid);
        Point2d pole = new(sphere.Domain(0).Mid, sphere.Domain(1).T0);
        Assert.False(sphere.IsAtSingularity(equator.X, equator.Y, exact: false));
        Assert.True(sphere.IsAtSingularity(pole.X, pole.Y, exact: false));
        Seq<Option<SurfaceCurvature>> sampled = await RhinoHost.RunAsync(new CurvatureSubject.OnSurface(sphere, [pole, equator]).Run(ModelGrid.Model));
        Assert.Collection(sampled, static singular => Assert.True(singular.IsNone), static regular => {
            using SurfaceCurvature curvature = Assert.Single(regular.ToSeq());
            Assert.Equal(1d / (Radius * Radius), curvature.Gaussian, RhinoMath.SqrtEpsilon);
            Assert.Equal(1d / Radius, Math.Abs(curvature.Mean), RhinoMath.SqrtEpsilon);
        });
    }

    [Fact]
    public Task HyperboloidSatisfiesItsImplicitEquationAfterRigidPlacement()
        => ModelGrid.Size.Select(ModelGrid.Size, ModelGrid.Offset, ModelGrid.Turn).SampleAsync(static async (waist, axial, offset, turn) => {
            Transform frameTransform = Transform.Translation(offset) * Transform.Rotation(turn.Angle, turn.Axis, Point3d.Origin);
            Plane frame = new(frameTransform * Point3d.Origin, frameTransform * Vector3d.XAxis, frameTransform * Vector3d.YAxis);
            using Surface surface =
                await RhinoHost.RunAsync(new SurfaceForm.Hyperboloid(waist, axial, new Interval(-2d, 3d)).Run(ModelGrid.Model, frame).Bind(static made => made.Only));
            Assert.True(surface.IsValidWithLog(out string log), log);
            Assert.All(
                from u in Seq(0d, 0.3, 0.8, 1d) from v in Seq(0d, 0.25, 0.4, 1d) select surface.PointAt(surface.Domain(0).ParameterAt(u), surface.Domain(1).ParameterAt(v)),
                point => {
                    Vector3d local = point - frame.Origin;
                    double z = local * frame.ZAxis;
                    Vector3d radial = local - z * frame.ZAxis;
                    Assert.Equal(1d, radial.SquareLength / (waist * waist) - z * z / (axial * axial), RhinoMath.SqrtEpsilon);
                    Assert.InRange(z, -2d * axial - ModelGrid.Model.Absolute, 3d * axial + ModelGrid.Model.Absolute);
                });
        });

    [Fact]
    public async Task RationalPolynomialLoweringPreservesAnAsymmetricPowerPatchOnItsOriginalDomain() {
        Matrix<double> x = Matrix<double>.Build.DenseOfRowArrays([0d, 0d], [2d, 1d], [0d, 0d]);
        Matrix<double> y = Matrix<double>.Build.DenseOfRowArrays([0d, 3d], [0d, 0d], [0d, 0d]);
        Matrix<double> z = Matrix<double>.Build.DenseOfRowArrays([0d, 1d], [0d, 0d], [1d, 0d]);
        Matrix<double> w = Matrix<double>.Build.DenseOfRowArrays([1d, 0.1], [0.25, 0d], [0d, 0d]);
        PolynomialPatch patch = new(
            HomogeneousGrid.Validated(x, y, z, w).ThrowIfFail(), ParameterSpan.Validated(-1d, 2d).ThrowIfFail(), ParameterSpan.Validated(1d, 5d).ThrowIfFail());
        Plane frame = new(new Point3d(3d, 7d, -2d), Vector3d.YAxis, Vector3d.ZAxis);
        using Surface lowered = await RhinoHost.RunAsync(new SurfaceForm.Polynomial(patch).Run(ModelGrid.Model, frame).Bind(static made => made.Only));
        NurbsSurface surface = Assert.IsType<NurbsSurface>(lowered);
        Assert.True(surface.IsValidWithLog(out string log), log);
        Assert.True(surface.IsRational);
        Assert.Equal(new Interval(-1d, 2d), surface.Domain(0));
        Assert.Equal(new Interval(1d, 5d), surface.Domain(1));
        Assert.Equal((2, 1), (surface.Degree(0), surface.Degree(1)));
        Assert.All(from u in Seq(-1d, 0.25, 2d) from v in Seq(1d, 3.25, 5d) select (u, v), station => {
            (double u, double v) = station;
            double weight = 1d + 0.25 * u + 0.1 * v;
            Point3d expected = frame.PointAt((2d * u + u * v) / weight, 3d * v / weight, (u * u + v) / weight);
            Assert.InRange(surface.PointAt(u, v).DistanceTo(expected), 0d, ModelGrid.Model.Absolute);
        });
    }

    [Fact]
    public Task ReparameterizingVLeavesUSpacingAndThePhysicalSurfaceUnchanged()
        => ModelGrid.Fraction.Select(ModelGrid.Fraction).SampleAsync(static async (u, v) => {
            Plane frame = new(new Point3d(2, 3, 5), Vector3d.ZAxis, Vector3d.XAxis);
            using PlaneSurface patch = new(frame, new Interval(-3, 7), new Interval(2, 6));
            using Surface result = await RhinoHost.RunAsync(new SurfaceEdit.Reparameterize(SurfaceDirection.V, new Interval(-1, 1))
                .Run(ModelGrid.Model, patch).Bind(static made => made.Only));
            Point3d expected = frame.PointAt(10d * u - 3d, 4d * v + 2d);
            Assert.InRange(result.PointAt(10d * u - 3d, 2d * v - 1d).DistanceTo(expected), 0d, ModelGrid.Model.Absolute);
            Assert.InRange(patch.PointAt(10d * u - 3d, 4d * v + 2d).DistanceTo(expected), 0d, ModelGrid.Model.Absolute);
        });

    [Fact]
    public Task APlaneOutsideTheBoxCoversEveryProjectedCornerWithPaddingOnBothSides()
        => Gen.Int[3, 20].Select(Gen.Int[4, 25], Gen.Int[1, 10]).SampleAsync(static async (y, z, percent) => {
            BoundingBox bounds = new(7, 3, -5, 11, 3 + y, z - 5);
            double padding = percent / 100d;
            using Surface patch = await RhinoHost.RunAsync(new SurfaceForm.Covering(bounds) { Padding = padding }
                .Run(ModelGrid.Model, Plane.WorldYZ).Bind(static made => made.Only));
            BoundingBox footprint = patch.GetBoundingBox(accurate: true);
            double extraY = padding * (1d + y);
            double extraZ = padding * (1d + z);
            Assert.InRange(footprint.Min.DistanceTo(new Point3d(0, 3 - extraY, -5 - extraZ)), 0d, ModelGrid.Model.Absolute);
            Assert.InRange(footprint.Max.DistanceTo(new Point3d(0, 3 + y + extraY, -5 + z + extraZ)), 0d, ModelGrid.Model.Absolute);
        });

    [Fact]
    public async Task UnrollingPreservesDistancesBetweenMarksAndReleasesThemWhenOnlyTheSheetIsTaken() {
        Plane frame = new(new Point3d(5, 7, 9), Vector3d.YAxis, Vector3d.ZAxis);
        using PlaneSurface sheet = new(frame, new Interval(0, 8), new Interval(0, 5));
        using Point first = new(frame.PointAt(1, 1));
        using Point last = new(frame.PointAt(5, 4));
        FlatShapes flat = await RhinoHost.RunAsync(new Flattening.Unrolled { Explode = Some(0d) }
            .Run(ModelGrid.Model, new FlatteningSubject(sheet) { Marks = [first, last] }));
        Point[] marks = [.. flat.Marks.Select(static row => Assert.IsType<Point>(row.Mark))];
        Assert.Equal(2, marks.Length);
        Assert.Equal(5d, marks[0].Location.DistanceTo(marks[1].Location), ModelGrid.Model.Absolute);
        using GeometryBase result = await RhinoHost.RunAsync(flat.Only);
        Assert.All(marks, static mark => Assert.True(mark.Disposed));
        Assert.Equal(40d, Assert.IsType<Brep>(result).GetArea(), 26d * ModelGrid.Model.Absolute);
        Assert.Equal(5d, first.Location.DistanceTo(last.Location), ModelGrid.Model.Absolute);
    }

    [Fact]
    public Task TheDeviationOfAPlaneFittedToParallelScanLayersIsHalfTheirSeparation()
        => ModelGrid.Point.Select(Gen.Int[1, 20]).Sample(static (origin, steps) => {
            double half = steps * ModelGrid.Model.Absolute;
            Plane plane = new(origin, Vector3d.ZAxis, Vector3d.XAxis);
            Seq<Point3d> samples =
                from x in Seq(-8d, 8d)
                from y in Seq(-4d, 4d)
                from z in Seq(-half, half)
                select plane.PointAt(x, y, z);
            (RecognizedSurface shape, double deviation) = PointFit.Planar.Fitted(samples).ThrowIfFail();
            Plane middle = Assert.IsType<RecognizedSurface.Planar>(shape).Value;
            Assert.Equal(half, deviation, RhinoMath.SqrtEpsilon);
            Assert.InRange(double.Abs(middle.DistanceTo(origin)), 0d, RhinoMath.SqrtEpsilon);
            Assert.Equal(1d, double.Abs(middle.Normal * plane.Normal), RhinoMath.SqrtEpsilon);
        });

    [Fact]
    public Task CurvatureAnalysisKeepsBothSphericalFacesInTheGaussianRange()
        => Gen.Int[2, 5].Select(Gen.Int[7, 11]).SampleAsync(static async (small, large) => {
            using Brep pair = new Sphere(Point3d.Origin, small).ToBrep();
            using Brep other = new Sphere(new Point3d(30, 0, 0), large).ToBrep();
            pair.Append(other);
            CurvatureAnalysisSettingsState settings = CurvatureAnalysisSettings.GetDefaultState();
            using Shapes<Mesh> analysis = await RhinoHost.RunAsync(new Tessellation.Curvature(settings).Run(ModelGrid.Model, pair));
            using MeshCurvatureStats stats = MeshCurvatureStats.CreateFromMeshes(analysis.Values, CurvatureStyle.GaussianCurvature);
            Assert.Equal(1d / (large * large), stats.Range.Min, RhinoMath.SqrtEpsilon);
            Assert.Equal(1d / (small * small), stats.Range.Max, RhinoMath.SqrtEpsilon);
        }, iter: 8);
}
