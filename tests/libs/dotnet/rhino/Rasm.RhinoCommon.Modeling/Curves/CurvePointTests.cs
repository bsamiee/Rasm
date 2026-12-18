using System.Globalization;
using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Curves;
using Rhino;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Curves;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class CurvePointTests {
    [Fact]
    public void AZeroDistanceLimitCannotSelectAPointOffTheCurve() {
        using LineCurve line = new(Point3d.Origin, new Point3d(10d, 0d, 0d));
        CurveAddress.Nearest address = new(new Point3d(3d, 2d, 0d)) { MaximumDistance = Some(0d) };
        _ = Expect.FailedReason(line.Parameter(address), RhinoReason.OutOfRange);
    }

    [Fact]
    public void CurveAddressesResolveToTheSamePhysicalStation()
        => ModelGrid.Size.Select(ModelGrid.Fraction, ModelGrid.Rigid,
            Gen.OneOf(CurveMeasure.Parameter, CurveMeasure.Length, CurveMeasure.NormalizedLength, CurveMeasure.NurbsForm))
            .Sample(static (length, fraction, rigid, measure) => {
                Point3d start = rigid * Point3d.Origin;
                Vector3d tangent = rigid * Vector3d.XAxis;
                using LineCurve line = new(start, start + length * tangent) { Domain = new Interval(-3d, 5d) };
                double parameter = -3d + 8d * fraction;
                CurveAddress.Along address = new(measure, measure.Map(parameter: parameter, length: fraction * length,
                    normalizedLength: fraction, nurbsForm: parameter));
                CurvePoint station = line.At(address).ThrowIfFail();
                Assert.Equal(parameter, station.Parameter, RhinoMath.SqrtEpsilon);
                RhinoHost.PointsClose(start + fraction * length * tangent, station.Point, ModelGrid.Model.Absolute);
            });

    [Fact]
    public void EachSideOfAKinkReportsTheTangentOfItsOwnSegment() {
        using PolylineCurve corner = new([Point3d.Origin, new Point3d(1d, 0d, 0d), new Point3d(1d, 1d, 0d)]);
        CurveAddress.Along kink = new(CurveMeasure.Parameter, 1d);
        CurvePoint below = corner.At(kink, side: CurveEvaluationSide.Below).ThrowIfFail();
        CurvePoint above = corner.At(kink, side: CurveEvaluationSide.Above).ThrowIfFail();
        Assert.True(below.Tangent.EpsilonEquals(Vector3d.XAxis, RhinoMath.SqrtEpsilon), string.Create(CultureInfo.InvariantCulture, $"{below.Tangent}"));
        Assert.True(above.Tangent.EpsilonEquals(Vector3d.YAxis, RhinoMath.SqrtEpsilon), string.Create(CultureInfo.InvariantCulture, $"{above.Tangent}"));
    }

    [Fact]
    public void CubicMomentCurveJetReportsItsNonzeroCurvatureAndTorsion() {
        using NurbsCurve cubic = NurbsCurve.Create(
            periodic: false, 3, [Point3d.Origin, new Point3d(1d / 3d, 0d, 0d), new Point3d(2d / 3d, 1d / 3d, 0d), new Point3d(1d, 1d, 1d)]);
        Assert.NotNull(cubic);
        cubic.Domain = new Interval(0d, 1d);
        CurvePoint station = cubic.At(new CurveAddress.Along(CurveMeasure.Parameter, 0.5), 3).ThrowIfFail();
        RhinoHost.PointsClose(new Point3d(0.5, 0.25, 0.125), station.Point, RhinoMath.SqrtEpsilon);
        Assert.Equal(48d / 61d, station.Torsion, RhinoMath.SqrtEpsilon);
        Assert.Equal(32d * Math.Sqrt(61d) / Math.Pow(41d, 1.5), station.Curvature.Length, RhinoMath.SqrtEpsilon);
        Assert.Equal(3, station.Derivatives.Count);
        Assert.InRange((station.Derivatives[2] - new Vector3d(0d, 0d, 6d)).Length, 0d, RhinoMath.SqrtEpsilon);
    }

    [Fact]
    public void SegmentAddressesAccumulateLengthFromEarlierSegments() {
        using PolyCurve curve = new();
        Assert.True(curve.Append(new Line(Point3d.Origin, new Point3d(3d, 0d, 0d))));
        Assert.True(curve.Append(new Line(new Point3d(3d, 0d, 0d), new Point3d(3d, 6d, 0d))));
        using Curve? held = curve.SegmentCurve(1);
        Curve segment = Assert.IsType<Curve>(held, exactMatch: false);
        CurveAddress at = new CurveAddress.OnSegment(1, segment.Domain.ParameterAt(0.25));
        Assert.Equal(4.5, curve.LengthAt(at).ThrowIfFail(), ModelGrid.Model.Absolute);
    }

    [Theory]
    [InlineData(-1)]
    [InlineData(2)]
    public void ALocalAddressCannotSelectAnAbsentSegment(int index) {
        using PolyCurve curve = new();
        Assert.True(curve.Append(new Line(Point3d.Origin, new Point3d(2, 0, 0))));
        Assert.True(curve.Append(new Line(new Point3d(2, 0, 0), new Point3d(2, 4, 0))));
        _ = Expect.FailedReason(curve.Parameter(new CurveAddress.OnSegment(index, 0d)), RhinoReason.OutOfRange);
    }

    [Fact]
    public void ALocalAddressCannotTreatASingleLineAsAPolycurve() {
        using LineCurve line = new(Point3d.Origin, new Point3d(2, 0, 0));
        _ = Expect.FailedReason(line.Parameter(new CurveAddress.OnSegment(0, 0d)), RhinoReason.Mismatched);
    }
}
