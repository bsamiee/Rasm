using CsCheck;
using Rasm.Geometry;
using Rasm.RhinoCommon.Modeling.Curves;
using Rhino;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class CurvesTests {

    // --- [NETWORKS]

    [Fact]
    public async Task EndpointJointsUseTransitiveClustersInFirstEncounterOrder() {
        double tolerance = ModelGrid.Model.Absolute;
        using LineCurve first = new(Point3d.Origin, new Point3d(0d, 10d * tolerance, 0d));
        using LineCurve separate = new(new Point3d(2d * tolerance, 0d, 0d), new Point3d(0d, 20d * tolerance, 0d));
        using LineCurve beyondFirst = new(new Point3d(1.5d * tolerance, 0d, 0d), new Point3d(0d, 30d * tolerance, 0d));
        using LineCurve bridge = new(new Point3d(0.75d * tolerance, 0d, 0d), new Point3d(0d, 40d * tolerance, 0d));
        TopologyGraph graph = await RhinoHost.RunAsync(new TopologySource.CurveNetwork([first, separate, beyondFirst, bridge]).Graph(ModelGrid.Model, Adjacency.Primal));
        Assert.Equal([0, 1, 2, 3, 4], graph.Graph.Vertices);
        Assert.Equal([(0, 1, 0), (0, 2, 1), (0, 3, 2), (0, 4, 3)], graph.Graph.Edges.OrderBy(static edge => edge.Tag).Select(static edge => (edge.Source, edge.Target, edge.Tag)));
    }

    // --- [PARAMETERS]

    [Fact]
    public void AscendingParametersPreserveDistinctOrderedStations()
        => ModelGrid.Coordinate.Select(ModelGrid.NearTolerance(ModelGrid.Model.Absolute), ModelGrid.Size).Sample(static (start, gap, tail) => {
            Seq<double> stations = [start, start + gap, start + gap + tail];
            Assert.Equal(stations, AscendingParameters.Validated(stations).ThrowIfFail().Values);
        });

    [Theory]
    [InlineData(0)]
    [InlineData(1)]
    public void FewerThanTwoParametersFailsAsOutOfRange(int count)
        => Assert.Equal(RhinoReason.OutOfRange, AscendingParameters.Validated(toSeq(Enumerable.Repeat(2d, count))).RequireFailure().Single<Fault<RhinoReason>>().Reason);

    [Theory]
    [InlineData(2d)]
    [InlineData(1d)]
    [InlineData(double.NaN)]
    public void NonIncreasingPairFailsAtItsIndex(double last) {
        Fault<RhinoReason> fault = AscendingParameters.Validated([0d, 2d, last]).RequireFailure().Single<Fault<RhinoReason>>();
        Assert.Equal((Some(RhinoReason.OutOfRange), Some(1)), (fault.Reason, fault.Index));
    }

    [Fact]
    public void FunctionRejectsBreaksOutsideItsDomainOrAtAnEndpoint() {
        Assert.Equal(RhinoReason.OutOfRange, ParametricCurve.Function.Validated(static t => new Point3d(t, 0d, 0d), new Interval(2d, 5d), [1d]).RequireFailure().Single<Fault<RhinoReason>>().Reason);
        Assert.Equal(RhinoReason.OutOfRange, ParametricCurve.Function.Validated(static t => new Point3d(t, 0d, 0d), new Interval(2d, 5d), [5d]).RequireFailure().Single<Fault<RhinoReason>>().Reason);
    }

    // --- [EVALUATION]

    [Fact]
    public void JetAndLengthResolveDifferentAddressesToTheSamePhysicalStation()
        => ModelGrid.Size.Select(ModelGrid.Fraction.Where(static fraction => fraction is > 0d and < 1d), ModelGrid.Turn, ModelGrid.Offset).Sample(static (length, fraction, turn, offset) => {
            Transform rigid = Transform.Translation(offset) * Transform.Rotation(turn.Angle, turn.Axis, Point3d.Origin);
            Point3d start = rigid * Point3d.Origin;
            Vector3d tangent = rigid * Vector3d.XAxis;
            using LineCurve line = new(start, start + (length * tangent)) { Domain = new Interval(-3d, 5d) };
            double parameter = -3d + (8d * fraction);
            Seq<CurveAddress> addresses = [new CurveAddress.Along(CurveMeasure.Parameter, parameter), new CurveAddress.Along(CurveMeasure.Length, fraction * length), new CurveAddress.Along(CurveMeasure.NormalizedLength, fraction)];
            Assert.All(addresses, address => {
                CurveJet jet = CurveEvaluation.Jet(line, address, 2, CurveEvaluationSide.Default).ThrowIfFail();
                Assert.Equal(parameter, jet.At.Parameter, RhinoMath.SqrtEpsilon);
                Assert.InRange(jet.At.Point.DistanceTo(start + (fraction * length * tangent)), 0d, ModelGrid.Model.Absolute);
                Assert.InRange((jet.Tangent - tangent).Length, 0d, RhinoMath.SqrtEpsilon);
                Assert.Equal(2, jet.Derivatives.Count);
                Assert.InRange((jet.Derivatives[0] - (length / 8d * tangent)).Length, 0d, RhinoMath.SqrtEpsilon);
                Assert.InRange(jet.Derivatives[1].Length + jet.Curvature.Length, 0d, RhinoMath.SqrtEpsilon);
                Assert.Equal(fraction * length, CurveEvaluation.LengthAt(line, address).ThrowIfFail(), ModelGrid.Model.Absolute);
            });
        });

    [Theory]
    [InlineData(0d, -3d)]
    [InlineData(1d, 5d)]
    public void BothEndsOfAnExactLineResolveToItsDomainEndpoints(double fraction, double parameter) {
        using LineCurve line = new(Point3d.Origin, new Point3d(8d, 0d, 0d)) { Domain = new Interval(-3d, 5d) };
        CurveAddress address = new CurveAddress.Along(CurveMeasure.NormalizedLength, fraction);
        Assert.Equal(parameter, CurveEvaluation.Resolve(line, address).ThrowIfFail());
        Assert.Equal(8d * fraction, CurveEvaluation.LengthAt(line, address).ThrowIfFail(), ModelGrid.Model.Absolute);
    }

    [Fact]
    public void CubicMomentCurveJetReportsItsNonzeroCurvatureAndTorsion() {
        using NurbsCurve cubic = NurbsCurve.Create(periodic: false, 3, [Point3d.Origin, new Point3d(1d / 3d, 0d, 0d), new Point3d(2d / 3d, 1d / 3d, 0d), new Point3d(1d, 1d, 1d)]);
        cubic.Domain = new Interval(0d, 1d);
        CurveJet jet = CurveEvaluation.Jet(cubic, new CurveAddress.Along(CurveMeasure.Parameter, 0.5), 3, CurveEvaluationSide.Default).ThrowIfFail();
        Assert.InRange(jet.At.Point.DistanceTo(new Point3d(0.5, 0.25, 0.125)), 0d, RhinoMath.SqrtEpsilon);
        Assert.Equal(48d / 61d, jet.Torsion, RhinoMath.SqrtEpsilon);
        Assert.Equal(32d * Math.Sqrt(61d) / Math.Pow(41d, 1.5), jet.Curvature.Length, RhinoMath.SqrtEpsilon);
        Assert.Equal(3, jet.Derivatives.Count);
        Assert.InRange((jet.Derivatives[2] - new Vector3d(0d, 0d, 6d)).Length, 0d, RhinoMath.SqrtEpsilon);
    }

    [Theory]
    [InlineData(-0.001)]
    [InlineData(1.001)]
    public void NormalizedLengthOutsideEitherEndFailsAsOutOfRange(double fraction) {
        using LineCurve line = new(Point3d.Origin, new Point3d(8d, 2d, 0d));
        Assert.Equal(RhinoReason.OutOfRange, CurveEvaluation.Resolve(line, new CurveAddress.Along(CurveMeasure.NormalizedLength, fraction)).RequireFailure().Single<Fault<RhinoReason>>().Reason);
    }

    [Fact]
    public void SegmentAddressResolvesInItsOwnDomainRatherThanTheWholePolycurve() {
        using PolyCurve curve = new();
        Assert.True(curve.Append(new Line(Point3d.Origin, new Point3d(3d, 0d, 0d))));
        Assert.True(curve.Append(new Line(new Point3d(3d, 0d, 0d), new Point3d(3d, 6d, 0d))));
        using Curve segment = curve.SegmentCurve(1);
        CurveAddress at = new CurveAddress.OnSegment(1, segment.Domain.ParameterAt(0.25));
        CurveJet jet = CurveEvaluation.Jet(curve, at, 1, CurveEvaluationSide.Default).ThrowIfFail();
        Assert.InRange(jet.At.Point.DistanceTo(new Point3d(3d, 1.5, 0d)), 0d, ModelGrid.Model.Absolute);
        Assert.Equal(4.5, CurveEvaluation.LengthAt(curve, at).ThrowIfFail(), ModelGrid.Model.Absolute);
        Assert.Equal(RhinoReason.OutOfRange, CurveEvaluation.Resolve(curve, new CurveAddress.OnSegment(2, 0d)).RequireFailure().Single<Fault<RhinoReason>>().Reason);
        Assert.Equal(RhinoReason.Mismatched, CurveEvaluation.Resolve(segment, new CurveAddress.OnSegment(0, 0d)).RequireFailure().Single<Fault<RhinoReason>>().Reason);
    }

    [Fact]
    public void ConcentricCurvesReportTheConstantRadialDeviationAtBothExtrema() {
        using ArcCurve inner = new(new Circle(4d));
        using ArcCurve outer = new(new Circle(7d));
        (CurveDeviation maximum, CurveDeviation minimum) = CurveEvaluation.Deviation(ModelGrid.Model, inner, outer).ThrowIfFail();
        Assert.All(Seq(maximum, minimum), static deviation => {
            Assert.Equal(3d, deviation.Distance, ModelGrid.Model.Absolute);
            Assert.Equal(3d, deviation.OnA.Point.DistanceTo(deviation.OnB.Point), ModelGrid.Model.Absolute);
            Assert.Equal(4d, deviation.OnA.Point.DistanceTo(Point3d.Origin), ModelGrid.Model.Absolute);
            Assert.Equal(7d, deviation.OnB.Point.DistanceTo(Point3d.Origin), ModelGrid.Model.Absolute);
        });
    }

    // --- [CHAMFER]

    [Fact]
    public async Task ClosedRectangleChamfersAllFourCornersIncludingItsOriginalSeam() {
        using Curve rectangle = Rectangle();
        using Curve chamfered = await RhinoHost.RunAsync(Edits.Apply(Stage.Geometry<Curve>(), rectangle, [CurveConstruction.Chamfer(ModelGrid.Model, 1d, 2d)]));
        Assert.True(chamfered.IsValidWithLog(out string log), log);
        Assert.True(chamfered.IsClosed);
        Assert.Equal(26d - (4d * (3d - Math.Sqrt(5d))), chamfered.GetLength(), ModelGrid.Model.Absolute);
        Assert.All(new Point3d[] { new(2d, 0d, 0d), new(7d, 0d, 0d), new(8d, 2d, 0d), new(8d, 4d, 0d), new(6d, 5d, 0d), new(1d, 5d, 0d), new(0d, 3d, 0d), new(0d, 1d, 0d) }, point => OnCurve(chamfered, point));
        Assert.True(chamfered.ClosestPoint(Point3d.Origin, out double nearest));
        Assert.Equal(2d / Math.Sqrt(5d), chamfered.PointAt(nearest).DistanceTo(Point3d.Origin), ModelGrid.Model.Absolute);
        Assert.Equal(26d, rectangle.GetLength(), ModelGrid.Model.Absolute);
    }

    [Theory]
    [InlineData(1d)]
    [InlineData(1.5)]
    public async Task AdjacentChamfersTouchingOrOverlappingFailAsOutOfRange(double before) {
        using Curve path = new PolylineCurve([Point3d.Origin, new Point3d(4d, 0d, 0d), new Point3d(4d, 2d, 0d), new Point3d(8d, 2d, 0d)]);
        Fault<RhinoReason> fault = (await CurveConstruction.Chamfer(ModelGrid.Model, before, 1d).Run(path).RequireFailureAsync()).Single<Fault<RhinoReason>>();
        Assert.Equal((Some(RhinoReason.OutOfRange), Some(1)), (fault.Reason, fault.Index));
    }

    [Fact]
    public async Task SeparatedChamfersPreserveEndpointsAndSubtractOnlyTheTwoCornerExcesses() {
        using Curve path = new PolylineCurve([Point3d.Origin, new Point3d(4d, 0d, 0d), new Point3d(4d, 2d, 0d), new Point3d(8d, 2d, 0d)]);
        using Curve chamfered = await RhinoHost.RunAsync(Edits.Apply(Stage.Geometry<Curve>(), path, [CurveConstruction.Chamfer(ModelGrid.Model, 0.5, 1d)]));
        Assert.False(chamfered.IsClosed);
        Assert.Equal(path.PointAtStart, chamfered.PointAtStart);
        Assert.Equal(path.PointAtEnd, chamfered.PointAtEnd);
        Assert.Equal(10d - (2d * (1.5 - Math.Sqrt(1.25))), chamfered.GetLength(), ModelGrid.Model.Absolute);
    }

    // --- [RIBBONS]

    [Fact]
    public async Task CircularRibbonOffsetWithoutSweepsPreservesItsPlaneAndOffsetsOutwardsByTheRequestedDistance() {
        using ArcCurve circle = new(new Circle(4d));
        Ribbon ribbon = await RhinoHost.RunAsync(CurveConstruction.RibbonOffset(circle, new RibbonOffsetParameters {
            OffsetDistance = 1d,
            BlendRadius = 1d,
            OffsetLocation = new Point3d(8d, 0d, 0d),
            OffsetPlaneVector3d = Vector3d.ZAxis,
            OffsetTolerance = ModelGrid.Model.Absolute,
            RibbonSurfaceGenerationMethod = RibbonOffsetSurfaceMethod.None,
        }));
        using Curve offset = ribbon.Offset;
        Assert.True(offset.IsClosed);
        Assert.Empty(ribbon.Rails);
        Assert.Equal(10d * Math.PI, offset.GetLength(), 8d * ModelGrid.Model.Absolute);
        Assert.All(Enumerable.Range(0, 8), at => OnCurve(offset, new Point3d(5d * Math.Cos(at * Math.PI / 4d), 5d * Math.Sin(at * Math.PI / 4d), 0d)));
        ribbon.CrossSections.Iter(static section => section.Dispose());
        ribbon.Surfaces.Iter(static surface => surface.Dispose());
    }

    // --- [TANGENCY]

    [Fact]
    public void TwoTangenciesLocateTheCircleThroughThePrescribedContactStations() {
        using LineCurve a = new(new Point3d(-5d, 0d, 0d), new Point3d(5d, 0d, 0d));
        using LineCurve b = new(new Point3d(0d, -10d, 0d), new Point3d(0d, 10d, 0d));
        Circle circle = CurveConstruction.TangentCircle(a, new CurveAddress.Along(CurveMeasure.Length, 7d), b, new CurveAddress.Along(CurveMeasure.Length, 12d)).ThrowIfFail();
        Assert.Equal(2d, circle.Radius, ModelGrid.Model.Absolute);
        Assert.InRange(circle.Center.DistanceTo(new Point3d(2d, 2d, 0d)), 0d, ModelGrid.Model.Absolute);
    }

    [Fact]
    public void ThreeTangenciesLocateTheIncenterOfAThreeFourFiveTriangle() {
        using LineCurve a = new(Point3d.Origin, new Point3d(4d, 0d, 0d));
        using LineCurve b = new(new Point3d(4d, 0d, 0d), new Point3d(0d, 3d, 0d));
        using LineCurve c = new(new Point3d(0d, 3d, 0d), Point3d.Origin);
        Circle circle = CurveConstruction.TangentCircle(a, new CurveAddress.Along(CurveMeasure.Length, 1d), b, new CurveAddress.Along(CurveMeasure.Length, 3d), c, new CurveAddress.Along(CurveMeasure.Length, 2d)).ThrowIfFail();
        Assert.Equal(1d, circle.Radius, ModelGrid.Model.Absolute);
        Assert.InRange(circle.Center.DistanceTo(new Point3d(1d, 1d, 0d)), 0d, ModelGrid.Model.Absolute);
    }

    // --- [PARAMETRIC]

    [Theory]
    [InlineData(-0.8)]
    [InlineData(0d)]
    [InlineData(1.1)]
    public void CircularInvoluteUnwindsSignedArcLengthOnEitherSideOfItsStart(double delta) {
        using ArcCurve circle = new(new Circle(3d)) { Domain = new Interval(0d, Math.Tau) };
        ParametricCurve.Involute involute = ParametricCurve.Involute.Validated(ModelGrid.Model, circle, Math.PI / 2d).ThrowIfFail();
        double theta = (Math.PI / 2d) + delta;
        Point3d expected = new(3d * (Math.Cos(theta) + (delta * Math.Sin(theta))), 3d * (Math.Sin(theta) - (delta * Math.Cos(theta))), 0d);
        Assert.InRange(involute.Point(theta).DistanceTo(expected), 0d, ModelGrid.Model.Absolute);
    }

    [Fact]
    public void InvoluteRejectsEvenASingleKinkAtAClosedSeam() {
        using NurbsCurve loop = NurbsCurve.Create(periodic: false, 3, [Point3d.Origin, new Point3d(3d, 0d, 0d), new Point3d(0d, 3d, 0d), Point3d.Origin]);
        Assert.True(loop.IsClosed);
        Assert.Equal(RhinoReason.Invalid, ParametricCurve.Involute.Validated(ModelGrid.Model, loop, loop.Domain.Mid).RequireFailure().Single<Fault<RhinoReason>>().Reason);
    }

    [Fact]
    public void EvoluteRejectsACubicWithAnInteriorInflection() {
        using NurbsCurve cubic = NurbsCurve.Create(periodic: false, 3, [new Point3d(-3d, -1d, 0d), new Point3d(-1d, 1d, 0d), new Point3d(1d, -1d, 0d), new Point3d(3d, 1d, 0d)]);
        Assert.Equal(RhinoReason.Invalid, ParametricCurve.Evolute.Validated(ModelGrid.Model, cubic).RequireFailure().Single<Fault<RhinoReason>>().Reason);
    }

    [Fact]
    public void EllipseEvoluteAtItsMajorAxisIsItsCenterOfCurvature() {
        using NurbsCurve ellipse = new Ellipse(Plane.WorldXY, 5d, 3d).ToNurbsCurve();
        ParametricCurve.Evolute evolute = ParametricCurve.Evolute.Validated(ModelGrid.Model, ellipse).ThrowIfFail();
        Assert.InRange(evolute.Point(ellipse.Domain.T0).DistanceTo(new Point3d(3.2, 0d, 0d)), 0d, ModelGrid.Model.Absolute);
    }

    // --- [LOWERINGS]

    [Fact]
    public async Task EllipseArcLoweringPreservesAnglesAndBothAxisRadiiInItsOwnFrame() {
        Plane frame = new(new Point3d(7d, -2d, 5d), Vector3d.YAxis, Vector3d.ZAxis);
        using NurbsCurve arc = await RhinoHost.RunAsync(new Ellipse(frame, 4d, 2d).ToNurbs(new Interval(0d, Math.PI / 2d)));
        Assert.InRange(arc.PointAtStart.DistanceTo(frame.PointAt(4d, 0d)), 0d, ModelGrid.Model.Absolute);
        Assert.InRange(arc.PointAtEnd.DistanceTo(frame.PointAt(0d, 2d)), 0d, ModelGrid.Model.Absolute);
        OnCurve(arc, frame.PointAt(2d * Math.Sqrt(2d), Math.Sqrt(2d)));
    }

    [Fact]
    public async Task RationalQuadraticLoweringTracesAQuarterCircleInsteadOfItsControlPolygon() {
        RationalQuadratic quarter = RationalQuadratic.Rho(new(2d, 0d, 0d), new(2d, 2d, 0d), new(0d, 2d, 0d), ConicRho.Validated(Math.Sqrt(2d) - 1d).ThrowIfFail());
        Plane frame = new(new Point3d(5d, 3d, -2d), Vector3d.ZAxis, Vector3d.XAxis);
        using NurbsCurve arc = await RhinoHost.RunAsync(quarter.ToNurbs(frame));
        Assert.True(arc.IsRational);
        Assert.Equal(Math.PI, arc.GetLength(), ModelGrid.Model.Absolute);
        OnCurve(arc, frame.PointAt(Math.Sqrt(2d), Math.Sqrt(2d)));
    }

    [Fact]
    public async Task HarmonicLoweringTracesAFullCircleInAnObliqueFrame() {
        AnalyticCurve harmonic = AnalyticCurve.Harmonic.Validated([new HarmonicTerm(1, new(3d, 0d, 0d), new(0d, 3d, 0d))]).ThrowIfFail();
        Plane frame = new(new Point3d(-4d, 5d, 7d), Vector3d.YAxis, Vector3d.ZAxis);
        using NurbsCurve circle = await RhinoHost.RunAsync(harmonic.ToNurbs(frame, ModelGrid.Model));
        Assert.True(circle.IsClosed);
        Assert.Equal(6d * Math.PI, circle.GetLength(), 8d * ModelGrid.Model.Absolute);
        Assert.All(Enumerable.Range(0, 8), at => OnCurve(circle, frame.PointAt(3d * Math.Cos(at * Math.PI / 4d), 3d * Math.Sin(at * Math.PI / 4d))));
    }

    [Fact]
    public async Task HermiteLoweringJoinsSpansAndIntersectsTheirStationsWithPrescribedTangents() {
        HermiteSpline spline = HermiteSpline.Through([
            new(new(0d, 0d, 0d), new(1d, 0d, 0d), new(3d, 0d, 0d)),
            new(new(3d, 2d, 0d), new(0d, 3d, 0d), new(0d, 6d, 0d)),
            new(new(5d, 4d, 0d), new(2d, 0d, 0d), new(1d, 0d, 0d)),
        ]).ThrowIfFail();
        using NurbsCurve curve = await RhinoHost.RunAsync(spline.ToNurbs(Plane.WorldXY));
        Assert.True(curve.IsValidWithLog(out string log), log);
        Assert.InRange(curve.PointAtStart.DistanceTo(Point3d.Origin), 0d, ModelGrid.Model.Absolute);
        Assert.InRange(curve.PointAtEnd.DistanceTo(new Point3d(5d, 4d, 0d)), 0d, ModelGrid.Model.Absolute);
        Assert.True(curve.ClosestPoint(new Point3d(3d, 2d, 0d), out double join));
        Assert.InRange(curve.PointAt(join).DistanceTo(new Point3d(3d, 2d, 0d)), 0d, ModelGrid.Model.Absolute);
        Assert.InRange((curve.TangentAt(join) - Vector3d.YAxis).Length, 0d, RhinoMath.SqrtEpsilon);
    }

    // --- [GEOMETRY]

    private static PolylineCurve Rectangle() => new([Point3d.Origin, new Point3d(8d, 0d, 0d), new Point3d(8d, 5d, 0d), new Point3d(0d, 5d, 0d), Point3d.Origin]);

    private static void OnCurve(Curve curve, Point3d point) {
        Assert.True(curve.ClosestPoint(point, out double t));
        Assert.InRange(curve.PointAt(t).DistanceTo(point), 0d, ModelGrid.Model.Absolute);
    }
}
