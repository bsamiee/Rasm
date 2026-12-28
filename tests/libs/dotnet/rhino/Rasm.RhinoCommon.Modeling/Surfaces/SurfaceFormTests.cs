using System.Runtime.Intrinsics;
using CsCheck;
using Rasm.Geometry;
using Rasm.Geometry.Curves;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Surfaces;
using Rhino;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Surfaces;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class SurfaceFormTests {

    // --- [GRIDS]

    [Fact]
    public Task APatchGridRefusesAMissingOrSurplusStation()
        => Gen.Int[2, 8].Select(Gen.Bool).SampleAsync(static async (columns, surplus) => {
            Seq<double> u = toSeq(Enumerable.Range(0, columns).Select(static column => (double)column));
            Seq<(Point3d, Vector3d, Vector3d, Vector3d)> stations =
                toSeq(Enumerable.Repeat((Point3d.Origin, Vector3d.XAxis, Vector3d.YAxis, Vector3d.Zero), 2 * columns + (surplus ? 1 : -1)));
            _ = await Expect.FailReasonAsync(new SurfaceForm.Hermite(u, [0d, 1d], stations).Run(ModelGrid.Model, Plane.WorldXY), RhinoReason.OutOfRange);
        });

    [Theory]
    [InlineData(0d, 0d)]
    [InlineData(0d, -1d)]
    [InlineData(0d, double.NaN)]
    [InlineData(0d, double.PositiveInfinity)]
    [InlineData(RhinoMath.UnsetValue, 1d)]
    public async Task ACompletePatchGridStillRequiresIncreasingValidParameters(double start, double end) {
        Seq<(Point3d, Vector3d, Vector3d, Vector3d)> stations =
            toSeq(Enumerable.Repeat((Point3d.Origin, Vector3d.XAxis, Vector3d.YAxis, Vector3d.Zero), 4));
        _ = await Expect.FailReasonAsync(new SurfaceForm.Hermite([0d, 1d], [start, end], stations).Run(ModelGrid.Model, Plane.WorldXY), RhinoReason.OutOfRange);
    }

    [Fact]
    public Task AnIncompleteRowCannotBeSilentlyDroppedFromAPointGrid()
        => Gen.Int[2, 12].Select(Gen.Int[2, 12]).SampleAsync(static async (columns, rows) => {
            Seq<Point3d> points = toSeq(Enumerable.Range(0, columns * rows - 1).Select(index => new Point3d(index % columns, index / columns, 0d)));
            SurfaceForm.Grid grid = new(points, columns) { UDegree = 1, VDegree = 1 };
            _ = await Expect.FailReasonAsync(grid.Run(ModelGrid.Model, Plane.WorldXY), RhinoReason.OutOfRange);
        });

    // --- [PATCHES]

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
            using Surface surface = await RhinoHost.RunAsync(new SurfaceForm.Hermite(u, v, stations).Run(ModelGrid.Model, Plane.WorldXY));

            Point2d at = new(-1d + uStep / 6d, vStep / 6d);
            Assert.True(surface.Evaluate(at.X, at.Y, 2, out _, out Vector3d[] partials));
            Assert.InRange((partials[3] - new Vector3d(0d, 0d, 3d)).Length, 0d, ModelGrid.Model.Absolute);
        }, iter: 16);

    [Fact]
    public Task RationalCoefficientsPreserveThePatchOnItsOriginalParameterDomains()
        => ModelGrid.Fraction.Select(ModelGrid.Fraction).SampleAsync(static async (alongU, alongV) => {
            ControlNet net = ControlNet.Power(
                [(2, ParameterSpan.Validated(-1d, 2d).ThrowIfFail()), (1, ParameterSpan.Validated(1d, 5d).ThrowIfFail())],
                [
                    Vector256.Create(0d, 0d, 0d, 1d), Vector256.Create(2d, 0d, 0d, 0.25d), Vector256.Create(0d, 0d, 1d, 0d),
                    Vector256.Create(0d, 3d, 1d, 0.1d), Vector256.Create(1d, 0d, 0d, 0d), Vector256<double>.Zero,
                ]).ThrowIfFail();
            Plane frame = new(new Point3d(3d, 7d, -2d), Vector3d.YAxis, Vector3d.ZAxis);

            using Surface surface = await RhinoHost.RunAsync(new SurfaceForm.Spline(net).Run(ModelGrid.Model, frame));

            double u = 3d * alongU - 1d;
            double v = 4d * alongV + 1d;
            double weight = 1d + 0.25 * u + 0.1 * v;
            Point3d expected = frame.PointAt((2d * u + u * v) / weight, 3d * v / weight, (u * u + v) / weight);
            RhinoHost.PointsClose(expected, surface.PointAt(u, v), ModelGrid.Model.Absolute);
            Assert.Equal(new Interval(-1d, 2d), surface.Domain(0));
            Assert.Equal(new Interval(1d, 5d), surface.Domain(1));
        }, iter: 16);

    [Fact]
    public Task AGridOfControlPointsUsesTheSecondIndexForVAndInterpolatesTheBilinearTwist()
        => ModelGrid.Frame.Select(ModelGrid.Fraction, ModelGrid.Fraction).SampleAsync(static async (frame, u, v) => {
            SurfaceForm.Grid grid = new([new(0, 0, 0), new(0, 3, 0), new(8, 0, 0), new(8, 3, 5)], 2) { UDegree = 1, VDegree = 1, Through = None };
            using Surface patch = await RhinoHost.RunAsync(grid.Run(ModelGrid.Model, frame));
            Point3d point = patch.PointAt(patch.Domain(0).ParameterAt(u), patch.Domain(1).ParameterAt(v));
            RhinoHost.PointsClose(frame.PointAt(8d * u, 3d * v, 5d * u * v), point, ModelGrid.Model.Absolute);
        }, iter: 16);

    // --- [PLANES_AND_REVOLUTIONS]

    [Fact]
    public async Task AFlatRevolutionCannotRepresentAHyperboloid() {
        SurfaceForm.Hyperboloid profile = new(2d, 0d, new Interval(-2d, 3d));
        _ = await Expect.FailReasonAsync(profile.Run(ModelGrid.Model, Plane.WorldXY), RhinoReason.OutOfRange);
    }

    [Theory]
    [InlineData(-0.1d)]
    [InlineData(double.NaN)]
    [InlineData(double.PositiveInfinity)]
    public async Task AProjectedFootprintRefusesPaddingThatCannotExpandIt(double padding) {
        SurfaceForm.Covering covering = new(toSeq(new BoundingBox(-4d, -3d, -1d, 4d, 3d, 1d).GetCorners())) { Padding = padding };
        _ = await Expect.FailReasonAsync(covering.Run(ModelGrid.Model, Plane.WorldXY), RhinoReason.OutOfRange);
    }
}
