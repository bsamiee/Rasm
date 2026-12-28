using CsCheck;
using Rasm.RhinoCommon.Modeling;
using Rasm.RhinoCommon.Modeling.Curves;
using Rhino;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Modeling.Curves;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class CurveReadingTests {
    [Fact]
    public void AZeroDistanceLimitCannotSelectAPointOffTheCurve() {
        using LineCurve line = new(Point3d.Origin, new Point3d(10, 0, 0));
        _ = Expect.FailedReason(line.Parameter((new Point3d(3, 2, 0), 0d)), RhinoReason.OutOfRange);
    }

    [Fact]
    public void CurveAddressesResolveToTheSamePhysicalStation()
        => ModelGrid.Size.Select(ModelGrid.Fraction, ModelGrid.Rigid,
            Gen.OneOf(CurveMeasure.Parameter, CurveMeasure.NormalizedParameter, CurveMeasure.Length, CurveMeasure.NormalizedLength, CurveMeasure.NurbsForm))
            .Sample(static (length, fraction, rigid, measure) => {
                Point3d start = rigid * Point3d.Origin;
                Vector3d tangent = rigid * Vector3d.XAxis;
                using LineCurve line = new(start, start + length * tangent) { Domain = new Interval(-3d, 5d) };
                double expected = -3d + 8d * fraction;
                GeometryAddress address = (measure, measure.Map(parameter: expected, normalizedParameter: fraction,
                    length: fraction * length, normalizedLength: fraction, nurbsForm: expected));
                (double parameter, Point3d point) = line.At(address).Map(static station => (station.Parameter, station.Point)).ThrowIfFail();
                Assert.Equal(expected, parameter, RhinoMath.SqrtEpsilon);
                RhinoHost.PointsClose(start + fraction * length * tangent, point, ModelGrid.Model.Absolute);
            });

    [Theory]
    [InlineData(CurveEvaluationSide.Below, 1d, 0d)]
    [InlineData(CurveEvaluationSide.Above, 0d, 1d)]
    public void EachSideOfAKinkReportsTheTangentOfItsOwnSegment(CurveEvaluationSide side, double x, double y) {
        using PolylineCurve corner = new([Point3d.Origin, new Point3d(1d, 0d, 0d), new Point3d(1d, 1d, 0d)]);
        Assert.Equal((Some(new Vector3d(x, y, 0d)), new Vector3d(x, y, 0d)),
            corner.At(1d, side: side).Map(static station => (station.Tangent, station.Derivatives[0])).ThrowIfFail());
    }

    [Fact]
    public void CubicMomentCurveJetReportsItsNonzeroCurvatureAndTorsion() {
        using NurbsCurve cubic = NurbsCurve.Create(
            periodic: false, 3, [Point3d.Origin, new Point3d(1d / 3d, 0d, 0d), new Point3d(2d / 3d, 1d / 3d, 0d), new Point3d(1d, 1d, 1d)]);
        Assert.NotNull(cubic);
        cubic.Domain = new Interval(0d, 1d);
        CurveEvaluation station = cubic.At(0.5, 3).ThrowIfFail();
        RhinoHost.PointsClose(new Point3d(0.5, 0.25, 0.125), station.Point, RhinoMath.SqrtEpsilon);
        Assert.Equal(48d / 61d, Assert.Single(station.Torsion.ToSeq()), RhinoMath.SqrtEpsilon);
        Assert.Equal(32d * Math.Sqrt(61d) / Math.Pow(41d, 1.5), Assert.Single(station.Curvature.ToSeq()).Length, RhinoMath.SqrtEpsilon);
        Assert.Equal(3, station.Derivatives.Count);
        Assert.InRange((station.Derivatives[2] - new Vector3d(0d, 0d, 6d)).Length, 0d, RhinoMath.SqrtEpsilon);
    }

    [Fact]
    public void SegmentAddressesAccumulateLengthFromEarlierSegments() {
        using PolyCurve curve = new();
        Assert.True(curve.Append(new Line(Point3d.Origin, new Point3d(3d, 0d, 0d))));
        Assert.True(curve.Append(new Line(new Point3d(3d, 0d, 0d), new Point3d(3d, 6d, 0d))));
        using Curve segment = curve.SegmentCurve(1);
        Assert.NotNull(segment);
        Assert.Equal(4.5, curve.LengthAt((1, segment.Domain.ParameterAt(0.25))).ThrowIfFail(), ModelGrid.Model.Absolute);
    }

    [Theory]
    [InlineData(-1)]
    [InlineData(2)]
    public void ALocalAddressCannotSelectAnAbsentSegment(int index) {
        using PolyCurve curve = new();
        Assert.True(curve.Append(new Line(Point3d.Origin, new Point3d(2, 0, 0))));
        Assert.True(curve.Append(new Line(new Point3d(2, 0, 0), new Point3d(2, 4, 0))));
        _ = Expect.FailedReason(curve.Parameter((index, 0d)), RhinoReason.OutOfRange);
    }

    [Fact]
    public void ALocalAddressCannotTreatASingleLineAsAPolycurve() {
        using LineCurve line = new(Point3d.Origin, new Point3d(2, 0, 0));
        _ = Expect.FailedReason(line.Parameter((0, 0d)), RhinoReason.Mismatched);
    }
}
