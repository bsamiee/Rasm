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
    [Fact]
    public async Task APlainMeshCannotSupplyAZeroCurvatureRangeWithoutPrincipalCurvatures() {
        using Mesh mesh = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(-6, 3), new Interval(-1, 9), 2, 2);
        _ = await Expect.FailReasonAsync(Tessellation.Curvature.Statistics([mesh], CurvatureStyle.GaussianCurvature), RhinoReason.Missing);
        _ = await Expect.FailReasonAsync(CurvatureSubject.Statistics(CurvatureStyle.GaussianCurvature, mesh), RhinoReason.Missing);
    }

    [Fact]
    public async Task ACurveCrossingBothNetworkFamiliesReportsASortingFailureToThePreview() {
        using LineCurve lower = new(new Point3d(-2, 1, 0), new Point3d(8, 1, 0));
        using LineCurve upper = new(new Point3d(-2, 4, 0), new Point3d(8, 4, 0));
        using LineCurve left = new(new Point3d(2, -2, 0), new Point3d(2, 8, 0));
        using LineCurve right = new(new Point3d(5, -2, 0), new Point3d(5, 8, 0));
        using LineCurve diagonal = new(new Point3d(-2, -2, 0), new Point3d(8, 8, 0));
        Fault<RhinoReason> fault = await Expect.FailReasonAsync(
            new Patch.Network().Run(ModelGrid.Model, [lower, upper, left, right, diagonal]), RhinoReason.Declined);
        Finding.Code code = Assert.IsType<Finding.Code>(Assert.Single(fault.Findings));
        Assert.Equal(NetworkFailure.Sorting, Assert.IsType<NetworkFailure>(code.Value));
    }

    [Theory]
    [InlineData(-0.1d)]
    [InlineData(double.NaN)]
    [InlineData(double.PositiveInfinity)]
    public async Task InvalidPaddingCannotSilentlyShrinkACoveringPlaneInsideItsBox(double padding) {
        BoundingBox bounds = new(-4d, -3d, -1d, 4d, 3d, 1d);
        _ = await Expect.FailReasonAsync(new SurfaceForm.Covering(bounds) { Padding = padding }.Run(ModelGrid.Model, Plane.WorldXY), RhinoReason.OutOfRange);
    }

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
        RhinoHost.PointsClose(new Point3d(0.5, 1.25, 10.1875), jet.Point, ModelGrid.Model.Absolute);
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
        RhinoHost.PointsClose(frame.PointAt(2d, -2d), constantU.PointAtStart, ModelGrid.Model.Absolute);
        RhinoHost.PointsClose(frame.PointAt(2d, 7d), constantU.PointAtEnd, ModelGrid.Model.Absolute);
        RhinoHost.PointsClose(frame.PointAt(-3d, -1d), constantV.PointAtStart, ModelGrid.Model.Absolute);
        RhinoHost.PointsClose(frame.PointAt(5d, -1d), constantV.PointAtEnd, ModelGrid.Model.Absolute);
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
        using SurfaceCurvature curvature = Assert.Single(sampled[0].ToSeq());
        Assert.Equal(0d, curvature.Gaussian, RhinoMath.SqrtEpsilon);
        Assert.Equal(0d, curvature.Mean, RhinoMath.SqrtEpsilon);
        Assert.True(sampled[1].IsNone);
    }

    [Fact]
    public async Task UntrimmedSphereSamplingRetainsASingularStationAsNone() {
        const double Radius = 4d;
        using RevSurface sphere = new Sphere(new Point3d(3d, -5d, 2d), Radius).ToRevSurface();
        Point2d equator = new(sphere.Domain(0).Mid, sphere.Domain(1).Mid);
        Point2d pole = new(sphere.Domain(0).Mid, sphere.Domain(1).T0);
        Seq<Option<SurfaceCurvature>> sampled = await RhinoHost.RunAsync(new CurvatureSubject.OnSurface(sphere, [pole, equator]).Run(ModelGrid.Model));
        Assert.Collection(sampled, static singular => Assert.True(singular.IsNone), static regular => {
            using SurfaceCurvature curvature = Assert.Single(regular.ToSeq());
            Assert.Equal(1d / (Radius * Radius), curvature.Gaussian, RhinoMath.SqrtEpsilon);
            Assert.Equal(1d / Radius, Math.Abs(curvature.Mean), RhinoMath.SqrtEpsilon);
        });
    }

    [Fact]
    public Task HyperboloidSatisfiesItsImplicitEquationAfterRigidPlacement()
        => ModelGrid.Size.Select(ModelGrid.Size, ModelGrid.Frame).SampleAsync(static async (waist, axial, frame) => {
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
        SurfaceForm.Polynomial patch = new(
            HomogeneousGrid.Validated(x, y, z, w).ThrowIfFail(), ParameterSpan.Validated(-1d, 2d).ThrowIfFail(), ParameterSpan.Validated(1d, 5d).ThrowIfFail());
        Plane frame = new(new Point3d(3d, 7d, -2d), Vector3d.YAxis, Vector3d.ZAxis);
        using Surface lowered = await RhinoHost.RunAsync(patch.Run(ModelGrid.Model, frame).Bind(static made => made.Only));
        NurbsSurface surface = Assert.IsType<NurbsSurface>(lowered);
        Assert.True(surface.IsValidWithLog(out string log), log);
        Assert.True(surface.IsRational);
        Assert.Equal(new Interval(-1d, 2d), surface.Domain(0));
        Assert.Equal(new Interval(1d, 5d), surface.Domain(1));
        Assert.All(from u in Seq(-1d, 0.25, 2d) from v in Seq(1d, 3.25, 5d) select (u, v), station => {
            (double u, double v) = station;
            double weight = 1d + 0.25 * u + 0.1 * v;
            Point3d expected = frame.PointAt((2d * u + u * v) / weight, 3d * v / weight, (u * u + v) / weight);
            RhinoHost.PointsClose(expected, surface.PointAt(u, v), ModelGrid.Model.Absolute);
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
            RhinoHost.PointsClose(expected, result.PointAt(10d * u - 3d, 2d * v - 1d), ModelGrid.Model.Absolute);
            RhinoHost.PointsClose(expected, patch.PointAt(10d * u - 3d, 4d * v + 2d), ModelGrid.Model.Absolute);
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
            RhinoHost.PointsClose(new Point3d(0, 3 - extraY, -5 - extraZ), footprint.Min, ModelGrid.Model.Absolute);
            RhinoHost.PointsClose(new Point3d(0, 3 + y + extraY, -5 + z + extraZ), footprint.Max, ModelGrid.Model.Absolute);
        });

    [Fact]
    public async Task UnrollingPreservesDistancesBetweenMarksAndReleasesThemWhenOnlyTheSheetIsTaken() {
        Plane frame = new(new Point3d(5, 7, 9), Vector3d.YAxis, Vector3d.ZAxis);
        using PlaneSurface sheet = new(frame, new Interval(0, 8), new Interval(0, 5));
        using Point first = new(frame.PointAt(1, 1));
        using Point last = new(frame.PointAt(5, 4));
        using LineCurve seam = new(first.Location, frame.PointAt(5, 1));
        FlatShapes flat = await RhinoHost.RunAsync(new Flattening.Unrolled { Explode = Some(0d) }
            .Run(ModelGrid.Model, new FlatteningSubject(sheet) { Marks = [first, seam, last] }));
        (GeometryBase mark, Option<int> source) = Assert.Single(flat.Marks, static row => row.Mark is Curve);
        Assert.Equal(Some(1), source);
        Curve flattened = Assert.IsAssignableFrom<Curve>(mark);
        Assert.Equal(4d, flattened.GetLength(), ModelGrid.Model.Absolute);
        Point[] marks = [.. flat.Marks.Select(static row => row.Mark).OfType<Point>()];
        Assert.Equal(2, marks.Length);
        Assert.Equal(5d, marks[0].Location.DistanceTo(marks[1].Location), ModelGrid.Model.Absolute);
        Assert.Contains(marks, point => point.Location.DistanceTo(flattened.PointAtStart) <= ModelGrid.Model.Absolute);
        Assert.Contains(marks, point => double.Abs(point.Location.DistanceTo(flattened.PointAtEnd) - 3d) <= ModelGrid.Model.Absolute);
        using GeometryBase result = await RhinoHost.RunAsync(flat.Only);
        Assert.True(flattened.Disposed);
        Assert.All(marks, static mark => Assert.True(mark.Disposed));
        Assert.Equal(40d, Assert.IsType<Brep>(result).GetArea(), 26d * ModelGrid.Model.Absolute);
        Assert.Equal(5d, first.Location.DistanceTo(last.Location), ModelGrid.Model.Absolute);
    }

    [Fact]
    public void TheDeviationOfAPlaneFittedToParallelScanLayersIsHalfTheirSeparation()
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
            using MeshCurvatureStats stats = await RhinoHost.RunAsync(CurvatureSubject.Statistics(CurvatureStyle.GaussianCurvature, analysis.Values));
            Assert.Equal(1d / (large * large), stats.Range.Min, RhinoMath.SqrtEpsilon);
            Assert.Equal(1d / (small * small), stats.Range.Max, RhinoMath.SqrtEpsilon);
        }, iter: 8);

    [Theory]
    [InlineData(0d)]
    [InlineData(-1d)]
    [InlineData(double.NaN)]
    [InlineData(double.PositiveInfinity)]
    public void HermiteStationsNeedIncreasingFiniteSpacingEvenWhenTheGridIsComplete(double end) {
        Seq<(Point3d, Vector3d, Vector3d, Vector3d)> stations = toSeq(Enumerable.Repeat((Point3d.Origin, Vector3d.XAxis, Vector3d.YAxis, Vector3d.Zero), 4));
        _ = Expect.FailedReason(HermiteGrid.Validated([0d, 1d], [0d, end], stations), RhinoReason.OutOfRange);
    }

    [Fact]
    public Task ACornerFitUsesTheSecondIndexForVAndInterpolatesTheBilinearTwist()
        => ModelGrid.Frame.Select(ModelGrid.Fraction, ModelGrid.Fraction).SampleAsync(static async (frame, u, v) => {
            PointGrid grid = PointGrid.Validated([frame.Origin, frame.PointAt(0, 3), frame.PointAt(8, 0), frame.PointAt(8, 3, 5)], 2).ThrowIfFail();
            using Surface patch = await RhinoHost.RunAsync(new SurfaceFit.Corners().Run(ModelGrid.Model, grid).Bind(static made => made.Only));
            Point3d point = patch.PointAt(patch.Domain(0).ParameterAt(u), patch.Domain(1).ParameterAt(v));
            RhinoHost.PointsClose(frame.PointAt(8d * u, 3d * v, 5d * u * v), point, ModelGrid.Model.Absolute);
        }, iter: 16);

    [Fact]
    public async Task DivisionReturnsTheLowerPartAndReleasesTheOtherSideWhenTakenAlone() {
        using PlaneSurface sheet = new(Plane.WorldYZ, new Interval(-4, 8), new Interval(1, 6));
        DividedSurface split = await RhinoHost.RunAsync(new SurfaceDivision.At(SurfaceDirection.U, -1d).Run(ModelGrid.Model, sheet));
        Surface upper = Assert.Single(split.Upper);
        using AreaMassProperties right = AreaMassProperties.Compute(upper);
        Assert.Equal(45d, right.Area, ModelGrid.Model.Absolute);
        using Surface lower = await RhinoHost.RunAsync(split.Only);
        Assert.True(upper.Disposed);
        using AreaMassProperties left = AreaMassProperties.Compute(lower);
        Assert.Equal(15d, left.Area, ModelGrid.Model.Absolute);
        RhinoHost.PointsClose(new Point3d(0, -2.5, 3.5), left.Centroid, ModelGrid.Model.Absolute);
    }

    [Fact]
    public async Task PullbackAndLiftRespectTheTrimmedCurveDomainInATiltedFrame() {
        Plane frame = new(new Point3d(-3, 4, 7), Vector3d.YAxis, Vector3d.ZAxis);
        using PlaneSurface surface = new(frame, new Interval(-5, 12), new Interval(-7, 8));
        using LineCurve space = new(frame.PointAt(-2, 1), frame.PointAt(10, 5)) { Domain = new Interval(2, 10) };
        FaceCurve.Pullback pullback = new(space) { Domain = Some(new Interval(4, 8)) };
        using Curve uv = await RhinoHost.RunAsync(pullback.Run(ModelGrid.Model, surface).Bind(static made => made.Only));
        RhinoHost.PointsClose(new Point3d(1, 2, 0), uv.PointAtStart, ModelGrid.Model.Absolute);
        RhinoHost.PointsClose(new Point3d(7, 4, 0), uv.PointAtEnd, ModelGrid.Model.Absolute);
        using Curve lifted = await RhinoHost.RunAsync(new FaceCurve.Lifted(uv).Run(ModelGrid.Model, surface).Bind(static made => made.Only));
        RhinoHost.PointsClose(frame.PointAt(1, 2), lifted.PointAtStart, ModelGrid.Model.Absolute);
        RhinoHost.PointsClose(frame.PointAt(7, 4), lifted.PointAtEnd, ModelGrid.Model.Absolute);
    }

    [Fact]
    public async Task ATrimmedIsocurveKeepsBothSidesOfAHoleUnderTheSameSourceIndex() {
        using PolylineCurve border = new(new Rectangle3d(Plane.WorldXY, 12, 8).ToPolyline());
        using ArcCurve hole = new(new Circle(new Point3d(6, 4, 0), 2d));
        using Brep plate = Assert.Single(Brep.CreatePlanarBreps([border, hole], ModelGrid.Model.Absolute));
        BrepFace face = plate.Faces[0];
        Assert.True(face.ClosestPoint(new Point3d(6, 1, 0), out double u, out double v));
        Assert.True(face.ClosestPoint(new Point3d(6, 7, 0), out double otherU, out double otherV));
        SurfaceDirection axis = double.Abs(u - otherU) < double.Abs(v - otherV) ? SurfaceDirection.U : SurfaceDirection.V;
        using Shapes<Curve> sections = await RhinoHost.RunAsync(new FaceCurve.IsoCurves(axis, [axis == SurfaceDirection.U ? u : v]).Run(ModelGrid.Model, face));
        Assert.Equal(Seq(Seq(0), Seq(0)), sections.Sources);
        Assert.Collection(sections.Values.OrderBy(static curve => curve.PointAtNormalizedLength(0.5d).Y),
            lower => RhinoHost.PointsClose(new Point3d(6, 1, 0), lower.PointAtNormalizedLength(0.5d), ModelGrid.Model.Absolute),
            upper => RhinoHost.PointsClose(new Point3d(6, 7, 0), upper.PointAtNormalizedLength(0.5d), ModelGrid.Model.Absolute));
    }

    [Fact]
    public void FittingSixAntipodalSamplesFindsTheTranslatedSphere()
        => ModelGrid.Point.Select(Gen.Int[2, 20]).Sample(static (center, radius) => {
            Seq<Point3d> samples = Seq(Vector3d.XAxis, Vector3d.YAxis, Vector3d.ZAxis)
                .Bind(axis => Seq(center + radius * axis, center - radius * axis));
            (RecognizedSurface shape, double deviation) = PointFit.Spherical.Fitted(samples).ThrowIfFail();
            Sphere fitted = Assert.IsType<RecognizedSurface.Spherical>(shape).Value;
            RhinoHost.PointsClose(center, fitted.Center, ModelGrid.Model.Absolute);
            Assert.Equal(radius, fitted.Radius, ModelGrid.Model.Absolute);
            Assert.InRange(deviation, 0d, ModelGrid.Model.Absolute);
        });
}
