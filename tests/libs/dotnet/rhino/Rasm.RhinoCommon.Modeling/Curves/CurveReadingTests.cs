using CsCheck;
using Rasm.Geometry.Curves;
using Rasm.RhinoCommon.Modeling.Curves;
using Rhino;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Curves;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class CurveReadingTests {

    // --- [ADDRESSES]

    [Fact]
    public void CurveAddressesResolveToTheSamePhysicalStation()
        => ModelGrid.Size.Select(ModelGrid.Fraction, ModelGrid.Rigid,
            Gen.OneOf(CurveMeasure.Parameter, CurveMeasure.NormalizedParameter, CurveMeasure.Length, CurveMeasure.NormalizedLength, CurveMeasure.NurbsForm))
            .Sample(static (length, fraction, rigid, measure) => {
                Point3d start = rigid * Point3d.Origin;
                Vector3d tangent = rigid * Vector3d.XAxis;
                using LineCurve line = new(start, start + length * tangent) { Domain = new Interval(-3d, 5d) };
                double expected = -3d + 8d * fraction;
                CurveAddress address = (measure, measure.Map(parameter: expected, normalizedParameter: fraction,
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
    public void SegmentAddressesAccumulateLengthFromEarlierSegments() {
        using PolyCurve curve = new();
        Assert.True(curve.Append(new Line(Point3d.Origin, new Point3d(3d, 0d, 0d))));
        Assert.True(curve.Append(new Line(new Point3d(3d, 0d, 0d), new Point3d(3d, 6d, 0d))));
        using Curve segment = curve.SegmentCurve(1);
        Assert.Equal(4.5, curve.LengthAt((1, segment.Domain.ParameterAt(0.25))).ThrowIfFail(), ModelGrid.Model.Absolute);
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
        Assert.Equal<Type>([typeof(VectorSegment.Line), typeof(VectorSegment.Arc), typeof(VectorSegment.Arc), typeof(VectorSegment.Line), typeof(VectorSegment.Line)],
            path.Segments.Map(static segment => segment.GetType()));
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
