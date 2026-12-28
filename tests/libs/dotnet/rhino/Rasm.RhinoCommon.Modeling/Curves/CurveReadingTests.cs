using CsCheck;
using Rasm.Geometry.Curves;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Curves;
using Rhino;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Curves;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class CurveReadingTests {

    // --- [ADDRESSES]

    [Fact]
    public void AZeroDistanceLimitCannotSelectAPointOffTheCurve() {
        using LineCurve line = new(Point3d.Origin, new Point3d(10d, 0d, 0d));
        CurveAddress address = (new Point3d(3d, 2d, 0d), 0d);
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
                CurveAddress address = (measure, measure.Map(parameter: parameter, normalizedParameter: fraction,
                    length: fraction * length, normalizedLength: fraction, nurbsForm: parameter));
                Rasm.RhinoCommon.Modeling.Curves.CurvePoint station = line.At(address).ThrowIfFail();
                Assert.Equal(parameter, station.Parameter, RhinoMath.SqrtEpsilon);
                RhinoHost.PointsClose(start + fraction * length * tangent, station.Point, ModelGrid.Model.Absolute);
            });

    [Fact]
    public void EachSideOfAKinkReportsTheTangentOfItsOwnSegment() {
        using PolylineCurve corner = new([Point3d.Origin, new Point3d(1d, 0d, 0d), new Point3d(1d, 1d, 0d)]);
        CurveAddress kink = (CurveMeasure.Parameter, 1d);
        Rasm.RhinoCommon.Modeling.Curves.CurvePoint below = corner.At(kink, side: CurveEvaluationSide.Below).ThrowIfFail();
        Rasm.RhinoCommon.Modeling.Curves.CurvePoint above = corner.At(kink, side: CurveEvaluationSide.Above).ThrowIfFail();
        Assert.Equal((Some(Vector3d.XAxis), Vector3d.XAxis), (below.Tangent, below.Derivatives[0]));
        Assert.Equal((Some(Vector3d.YAxis), Vector3d.YAxis), (above.Tangent, above.Derivatives[0]));
    }

    [Fact]
    public async Task CubicMomentCurveJetReportsItsNonzeroCurvatureAndTorsion() {
        using NurbsCurve cubic = NurbsCurve.Create(
            periodic: false, 3, [Point3d.Origin, new Point3d(1d / 3d, 0d, 0d), new Point3d(2d / 3d, 1d / 3d, 0d), new Point3d(1d, 1d, 1d)]);
        Assert.NotNull(cubic);
        cubic.Domain = new Interval(0d, 1d);
        Rasm.RhinoCommon.Modeling.Curves.CurvePoint station = await RhinoHost.RunAsync(RhinoHost.Bound(IO.lift(() => cubic.At((CurveMeasure.Parameter, 0.5), 3))));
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
        CurveAddress at = (1, segment.Domain.ParameterAt(0.25));
        Assert.Equal(4.5, curve.LengthAt(at).ThrowIfFail(), ModelGrid.Model.Absolute);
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

    // --- [PATHS]

    [Theory]
    [InlineData(1)]
    [InlineData(-1)]
    public async Task AnOutlineKeepsItsLinesAndTurnsItsArcWithTheFrame(int up) {
        using PolyCurve outline = new();
        Assert.True(outline.Append(new Line(new Point3d(0, 0, 0), new Point3d(4, 0, 0))));
        Assert.True(outline.Append(new Arc(new Point3d(4, 0, 0), new Point3d(5, 1, 0), new Point3d(4, 2, 0))));
        Assert.True(outline.Append(new Line(new Point3d(4, 2, 0), new Point3d(0, 2, 0))));
        Assert.True(outline.Append(new Line(new Point3d(0, 2, 0), new Point3d(0, 0, 0))));

        VectorSubpath path = await RhinoHost.RunAsync(outline.Subpath(ModelGrid.Model, new Plane(Point3d.Origin, Vector3d.XAxis, up * Vector3d.YAxis)));

        Assert.True(path.Closed);
        Assert.Equal(path.Start, path.Segments[^1].End);
        Assert.Equal<Type>([typeof(VectorSegment.Line), typeof(VectorSegment.Arc), typeof(VectorSegment.Arc), typeof(VectorSegment.Line), typeof(VectorSegment.Line)], path.Segments.Map(static segment => segment.GetType()));
        VectorSegment.Arc turned = Assert.IsType<VectorSegment.Arc>(path.Segments[2]);
        Assert.Equal(up > 0, turned.Sweep);
        Assert.Equal(1d, turned.RadiusX, ModelGrid.Model.Absolute);
        Assert.Equal(2d * up, turned.End.Imaginary, ModelGrid.Model.Absolute);
    }

    [Fact]
    public async Task ACircleIsArcsThatGoTheWayItWasDrawn() {
        using ArcCurve circle = new(new Circle(new Plane(new Point3d(3, 0, 0), -Vector3d.ZAxis), 2d));

        VectorSubpath path = await RhinoHost.RunAsync(circle.Subpath(ModelGrid.Model, Plane.WorldXY));

        Assert.All(path.Segments, static segment => Assert.False(Assert.IsType<VectorSegment.Arc>(segment).Sweep));
        Assert.Equal(4d * double.Pi, new VectorPath(path).Length, 1e-6d);
    }
}
