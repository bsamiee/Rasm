using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Placement;
using Rhino;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Placement;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class DecompositionTests {

    // --- [AFFINE_TRANSFORMS]

    [Fact]
    public void RecompositionPreservesAShearFollowedByATranslation()
        => ModelGrid.Point.Select(ModelGrid.Offset, Gen.Int[1, 6]).Sample(static (point, offset, shear) => {
            Transform input = new(1d) { M01 = shear, M03 = offset.X, M13 = offset.Y, M23 = offset.Z };
            Transform rebuilt = Decomposition.Of(input, RhinoMath.ZeroTolerance).ThrowIfFail().Composed;

            RhinoHost.PointsClose(new Point3d(point.X + shear * point.Y, point.Y, point.Z) + offset, rebuilt * point, ModelGrid.Model.Absolute);
        });

    [Theory]
    [InlineData(2d)]
    [InlineData(-2d)]
    public void AUniformScaleKeepsItsSignAndLeavesTheTranslationUnscaled(double scale) {
        Transform input = new(scale) { M03 = 5d, M13 = -3d };
        Decomposition.Similarity parts = Assert.IsType<Decomposition.Similarity>(Decomposition.Of(input, RhinoMath.ZeroTolerance).ThrowIfFail());
        Assert.Equal(scale, parts.Dilation, RhinoMath.ZeroTolerance);
        RhinoHost.PointsClose(new Point3d(5d + scale, -3d + 2d * scale, 3d * scale), parts.Composed * new Point3d(1, 2, 3), RhinoMath.ZeroTolerance);
    }

    [Theory]
    [InlineData(-double.Epsilon)]
    [InlineData(double.NaN)]
    [InlineData(double.PositiveInfinity)]
    public void EvenAnIdentityTransformRequiresAValidTolerance(double tolerance)
        => Assert.Equal(tolerance, Assert.IsType<double>(Expect.FailedReason(Decomposition.Of(Transform.Identity, tolerance), RhinoReason.OutOfRange).Subject));

    [Fact]
    public void PerspectiveCannotBeInterpretedAsAnAffineTransform()
        => Gen.Int[0, 2].Select(Gen.Double[0.01d, 1d]).Sample(static (column, weight) => {
            Transform perspective = new(1d) { [3, column] = weight };

            _ = Expect.FailedReason(Decomposition.Of(perspective, RhinoMath.ZeroTolerance), RhinoReason.Unsupported);
        });

    // --- [INTERPOLATION]

    [Fact]
    public void AnglesOnOppositeSidesOfAHalfTurnInterpolateAcrossTheShortArc()
        => Gen.Double[0.05d, 0.7d].Select(Gen.Double[0.05d, 0.7d], ModelGrid.Fraction).Sample(static (left, right, fraction) => {
            double start = double.Pi - left;
            double unwrappedEnd = double.Pi + right;
            Decomposition from = new Decomposition.Rigid(Vector3d.Zero, Transform.Rotation(start, Vector3d.ZAxis, Point3d.Origin));
            Decomposition to = new Decomposition.Rigid(Vector3d.Zero, Transform.Rotation(unwrappedEnd - double.Tau, Vector3d.ZAxis, Point3d.Origin));
            Transform between = from.Toward(to).Bind(at => at(fraction)).ThrowIfFail();
            (double y, double x) = double.SinCos(double.Lerp(start, unwrappedEnd, fraction));

            RhinoHost.PointsClose(new Point3d(x, y, 0d), between * new Point3d(1d, 0d, 0d), RhinoMath.SqrtEpsilon);
        });

    [Fact]
    public void InterpolatingReflectionsTurnsTheMirrorNormalAndBlendsTranslation()
        => ModelGrid.Frame.Select(ModelGrid.Point, Gen.Int[1, 89], ModelGrid.Fraction).Sample(static (frame, endPoint, degrees, fraction) => {
            double angle = RhinoMath.ToRadians(degrees);
            Vector3d endNormal = NormalAt(angle);
            Transform start = Transform.Mirror(frame.Origin, frame.ZAxis);
            Transform end = Transform.Mirror(endPoint, endNormal);
            Decomposition from = Decomposition.Of(start, RhinoMath.ZeroTolerance).ThrowIfFail();
            Decomposition to = Decomposition.Of(end, RhinoMath.ZeroTolerance).ThrowIfFail();
            Transform between = from.Toward(to).Bind(at => at(fraction)).ThrowIfFail();

            Point3d origin = Point3d.Origin;
            Vector3d shift = (1d - fraction) * 2d * ((frame.Origin - origin) * frame.ZAxis) * frame.ZAxis
                + fraction * 2d * ((endPoint - origin) * endNormal) * endNormal;
            Vector3d normal = NormalAt(fraction * angle);
            Assert.All<Point3d>([origin, new(Vector3d.XAxis), new(Vector3d.YAxis), new(Vector3d.ZAxis)], point =>
                RhinoHost.PointsClose(point - 2d * ((point - origin) * normal) * normal + shift, between * point, RhinoMath.SqrtEpsilon));

            Vector3d NormalAt(double radians) {
                (double sin, double cos) = double.SinCos(radians);
                return cos * frame.ZAxis + sin * frame.XAxis;
            }
        });

    [Fact]
    public void InterpolationBetweenOppositeOrientationsRefusesToCollapseAnAxis() {
        Decomposition from = new Decomposition.Rigid(Vector3d.Zero, Transform.Mirror(Plane.WorldXY));
        Decomposition to = new Decomposition.Rigid(Vector3d.Zero, Transform.Identity);

        _ = Expect.FailedReason(from.Toward(to), RhinoReason.Mismatched);
    }

    [Fact]
    public void InterpolatedStretchAndTranslationFollowTheirOwnLinearScales()
        => ModelGrid.Point.Select(ModelGrid.Fraction, ModelGrid.Offset, Gen.Double[0.2d, 0.8d]).Sample(static (point, t, offset, scale) => {
            Decomposition from = new Decomposition.Rigid(Vector3d.Zero, Transform.Identity);
            Decomposition to = new Decomposition.Affine(offset, Transform.Identity, Transform.Identity, new Vector3d(scale, 2d, 3d));
            Transform between = from.Toward(to).Bind(at => at(t)).ThrowIfFail();
            Point3d expected = new(point.X * double.Lerp(1d, scale, t), point.Y * (1d + t), point.Z * (1d + 2d * t));

            RhinoHost.PointsClose(expected + t * offset, between * point, ModelGrid.Model.Absolute);
        });

    [Theory]
    [InlineData(-0.01d)]
    [InlineData(1.01d)]
    [InlineData(double.NaN)]
    [InlineData(double.PositiveInfinity)]
    public void InterpolationRefusesInvalidFractions(double fraction) {
        Decomposition end = new Decomposition.Rigid(Vector3d.Zero, Transform.Identity);

        _ = Expect.FailedReason(end.Toward(end).Bind(at => at(fraction)), RhinoReason.OutOfRange);
    }

    [Fact]
    public void ACollapsedAxisCanBeRecomposedButCannotBeInterpolated() {
        Transform input = new(2d) { M11 = 0d, M22 = 4d, M13 = 5d };
        Decomposition.Singular flat = Assert.IsType<Decomposition.Singular>(Decomposition.Of(input, 0d).ThrowIfFail());
        Decomposition full = new Decomposition.Rigid(Vector3d.Zero, Transform.Identity);

        Assert.Equal(new Point3d(4, 5, 16), flat.Composed * new Point3d(2, 3, 4));
        _ = Expect.FailedReason(flat.Toward(full), RhinoReason.Unsupported);
    }
}
