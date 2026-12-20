using CsCheck;
using MathNet.Numerics.LinearAlgebra;
using Rasm.Geometry.Curves;
using Rasm.Geometry.Splines;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Surfaces;
using Rhino;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Surfaces;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class SurfaceFormTests {

    // --- [HERMITE_GRIDS]

    [Fact]
    public void APatchGridRefusesAMissingOrSurplusStation()
        => Gen.Int[2, 8].Select(Gen.Bool).Sample(static (columns, surplus) => {
            int count = 2 * columns + (surplus ? 1 : -1);
            Seq<double> u = toSeq(Enumerable.Range(0, columns).Select(static column => (double)column));
            Seq<(Point3d, Vector3d, Vector3d, Vector3d)> stations =
                toSeq(Enumerable.Repeat((Point3d.Origin, Vector3d.XAxis, Vector3d.YAxis, Vector3d.Zero), count));

            _ = Expect.FailedReason(HermiteGrid.Validated(u, [0d, 1d], stations), RhinoReason.OutOfRange);
        });

    [Theory]
    [InlineData(0d, 0d)]
    [InlineData(0d, -1d)]
    [InlineData(0d, double.NaN)]
    [InlineData(0d, double.PositiveInfinity)]
    [InlineData(RhinoMath.UnsetValue, 1d)]
    public void ACompletePatchGridStillRequiresIncreasingValidParameters(double start, double end) {
        Seq<(Point3d, Vector3d, Vector3d, Vector3d)> stations =
            toSeq(Enumerable.Repeat((Point3d.Origin, Vector3d.XAxis, Vector3d.YAxis, Vector3d.Zero), 4));

        _ = Expect.FailedReason(HermiteGrid.Validated([0d, 1d], [start, end], stations), RhinoReason.OutOfRange);
    }

    // --- [INTERPOLATION]

    [Fact]
    public Task AQuadraticPatchReproducesItsMixedPartialBetweenStations()
        => Gen.Int[1, 17].Select(Gen.Int[1, 17]).SampleAsync(static async (uStep, vStep) => {
            Seq<double> u = [-1d, 2d];
            Seq<double> v = [-2d, 0d, 3d];
            Seq<(Point3d Point, Vector3d UTangent, Vector3d VTangent, Vector3d Twist)> stations =
                (from x in u
                 from y in v
                 select (new Point3d(x, y, 2d * x * x + 3d * x * y + 5d * y * y),
                     new Vector3d(1d, 0d, 4d * x + 3d * y), new Vector3d(0d, 1d, 3d * x + 10d * y), new Vector3d(0d, 0d, 3d))).Strict();
            HermiteGrid grid = HermiteGrid.Validated(u, v, stations).ThrowIfFail();

            using Surface surface = await RhinoHost.RunAsync(
                new SurfaceForm.Hermite(grid).Run(ModelGrid.Model, Plane.WorldXY).Bind(static made => made.Only));

            Point2d at = new(-1d + uStep / 6d, vStep / 6d);
            Assert.True(surface.Evaluate(at.X, at.Y, 2, out _, out Vector3d[] partials));
            Assert.InRange((partials[3] - new Vector3d(0d, 0d, 3d)).Length, 0d, ModelGrid.Model.Absolute);
        }, iter: 16);

    [Fact]
    public Task RationalCoefficientsPreserveThePatchOnItsOriginalParameterDomains()
        => ModelGrid.Fraction.Select(ModelGrid.Fraction).SampleAsync(static async (alongU, alongV) => {
            Matrix<double> x = Matrix<double>.Build.DenseOfRowArrays([0d, 0d], [2d, 1d], [0d, 0d]);
            Matrix<double> y = Matrix<double>.Build.DenseOfRowArrays([0d, 3d], [0d, 0d], [0d, 0d]);
            Matrix<double> z = Matrix<double>.Build.DenseOfRowArrays([0d, 1d], [0d, 0d], [1d, 0d]);
            Matrix<double> w = Matrix<double>.Build.DenseOfRowArrays([1d, 0.1], [0.25, 0d], [0d, 0d]);
            SurfaceForm.Polynomial patch = new(
                HomogeneousGrid.Validated(x, y, z, w).ThrowIfFail(), ParameterSpan.Validated(-1d, 2d).ThrowIfFail(), ParameterSpan.Validated(1d, 5d).ThrowIfFail());
            Plane frame = new(new Point3d(3d, 7d, -2d), Vector3d.YAxis, Vector3d.ZAxis);

            using Surface surface = await RhinoHost.RunAsync(patch.Run(ModelGrid.Model, frame).Bind(static made => made.Only));

            double u = 3d * alongU - 1d;
            double v = 4d * alongV + 1d;
            double weight = 1d + 0.25 * u + 0.1 * v;
            Point3d expected = frame.PointAt((2d * u + u * v) / weight, 3d * v / weight, (u * u + v) / weight);
            RhinoHost.PointsClose(expected, surface.PointAt(u, v), ModelGrid.Model.Absolute);
            Assert.Equal(new Interval(-1d, 2d), surface.Domain(0));
            Assert.Equal(new Interval(1d, 5d), surface.Domain(1));
        }, iter: 16);

    // --- [REVOLUTION]

    [Fact]
    public async Task AFlatRevolutionCannotRepresentAHyperboloid() {
        SurfaceForm.Hyperboloid profile = new(2d, 0d, new Interval(-2d, 3d));
        _ = await Expect.FailReasonAsync(profile.Run(ModelGrid.Model, Plane.WorldXY), RhinoReason.OutOfRange);
    }

    // --- [COVERAGE]

    [Theory]
    [InlineData(-0.1d)]
    [InlineData(double.NaN)]
    [InlineData(double.PositiveInfinity)]
    public async Task AProjectedFootprintRefusesPaddingThatCannotExpandIt(double padding) {
        BoundingBox bounds = new(-4d, -3d, -1d, 4d, 3d, 1d);
        _ = await Expect.FailReasonAsync(new SurfaceForm.Covering(bounds) { Padding = padding }.Run(ModelGrid.Model, Plane.WorldXY), RhinoReason.OutOfRange);
    }
}
