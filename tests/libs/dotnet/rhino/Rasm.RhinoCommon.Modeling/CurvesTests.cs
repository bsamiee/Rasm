using CsCheck;
using Rasm.Geometry;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Analysis;
using Rasm.RhinoCommon.Modeling.Curves;
using Rasm.RhinoCommon.Modeling.Placement;
using Rhino;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests;

public sealed class CurvesTests {
    [Fact]
    public async Task RefitCannotClipAnOutOfDomainRequestToTheAvailablePartOfTheCurve() {
        using NurbsCurveFitParameters parameters = new();
        using ArcCurve arc = new(new Arc(Plane.WorldXY, 8d, double.Pi));
        CurveEdit.Refit fit = new(parameters) { Domain = Some(new Interval(arc.Domain.Mid, arc.Domain.T1 + 1d)) };
        _ = await Expect.FailReasonAsync(fit.Fitted(arc), RhinoReason.OutOfRange);
    }

    [Fact]
    public void AValidLocalParameterCannotRescueAMissingSegmentOrTurnALineIntoAPolycurve() {
        using LineCurve line = new(Point3d.Origin, new Point3d(4, 0, 0));
        using PolyCurve path = new();
        Assert.True(path.Append(new Line(Point3d.Origin, new Point3d(4, 0, 0))));
        Assert.True(path.Append(new Line(new Point3d(4, 0, 0), new Point3d(4, 3, 0))));
        _ = Expect.FailedReason(line.Parameter(new CurveAddress.OnSegment(0, 0.5d)), RhinoReason.Mismatched);
        _ = Expect.FailedReason(path.Parameter(new CurveAddress.OnSegment(2, 0.5d)), RhinoReason.OutOfRange);
    }

    [Fact]
    public async Task TwoTangenciesFitTheCircleBetweenParallelLinesOnUnrelatedDomains() {
        using LineCurve lower = new(new Line(new Point3d(-5, -3, 0), new Point3d(5, -3, 0)), 10, 20);
        using LineCurve upper = new(new Line(new Point3d(7, 3, 0), new Point3d(-3, 3, 0)), -10, 0);
        using Curve fitted = await RhinoHost.RunAsync(new CurveJoint.TangentCircle()
            .Run(ModelGrid.Model, (new CurvePick(lower, 17d), new CurvePick(upper, -5d))).Bind(static shapes => shapes.Only));
        Assert.True(fitted.TryGetCircle(out Circle circle));
        Assert.Equal(0d, circle.Center.Y, ModelGrid.Model.Absolute);
        Assert.Equal(0d, circle.Center.Z, ModelGrid.Model.Absolute);
        Assert.InRange(circle.Center.X, -3d, 5d);
        Assert.Equal(3d, circle.Radius, ModelGrid.Model.Absolute);
    }

    [Fact]
    public async Task IndependentBulgesCannotEraseDifferentContinuityRequirements() {
        using LineCurve first = new(Point3d.Origin, new Point3d(4, 0, 0));
        using LineCurve second = new(new Point3d(6, 2, 0), new Point3d(6, 8, 0));
        CurveJoint.Blend blend = new(BlendContinuity.Tangency, BlendContinuity.Curvature) { Bulges = Some((0.5d, 1.5d)) };
        _ = await Expect.FailReasonAsync(blend.Run(ModelGrid.Model, (new CurvePick(first, first.Domain.T1), new CurvePick(second, second.Domain.T0))),
            RhinoReason.Unsupported);
    }

    [Fact]
    public Task AClockwiseArcAndItsCounterclockwiseNeighborMeetAtTheScaledJointInTheLocalFrame()
        => ModelGrid.Frame.Select(Gen.Int[2, 9]).SampleAsync(static async (frame, scale) => {
            ArcChain chain = ArcChain.Validated([
                new CircularArc(new(1, 2), new(1, 5), -double.Pi / 2d),
                new CircularArc(new(7, 2), new(4, 2), double.Pi / 2d),
            ], ModelGrid.Model.Absolute).ThrowIfFail();
            using Curve path = await RhinoHost.RunAsync(new CurveForm.Arcs(chain) { Scale = scale }
                .Run(ModelGrid.Model, frame).Bind(static shapes => shapes.Only));
            RhinoHost.PointsClose(frame.PointAt(scale, 5 * scale), path.PointAtStart, ModelGrid.Model.Absolute);
            RhinoHost.PointsClose(frame.PointAt(4 * scale, 2 * scale), path.PointAtNormalizedLength(0.5d), ModelGrid.Model.Absolute);
            RhinoHost.PointsClose(frame.PointAt(7 * scale, -scale), path.PointAtEnd, ModelGrid.Model.Absolute);
            Assert.Equal(3d * double.Pi * scale, path.GetLength(), ModelGrid.Model.Absolute);
        }, iter: 12);

    [Fact]
    public Task AnEllipticArcScalesEachAxisAboutThePlacedCenterAndKeepsItsTrim()
        => ModelGrid.Frame.SampleAsync(static async frame => {
            CurveForm.Elliptic quadrant = new(7d, 3d) { Angles = Some(new Interval(double.Pi / 2d, double.Pi)) };
            using Curve arc = await RhinoHost.RunAsync(quadrant.Run(ModelGrid.Model, frame).Bind(static shapes => shapes.Only));
            RhinoHost.PointsClose(frame.PointAt(0, 3), arc.PointAtStart, ModelGrid.Model.Absolute);
            RhinoHost.PointsClose(frame.PointAt(-7, 0), arc.PointAtEnd, ModelGrid.Model.Absolute);
            Point3d at = arc.PointAtNormalizedLength(0.5d);
            Vector3d local = at - frame.Origin;
            double x = local * frame.XAxis / 7d;
            double y = local * frame.YAxis / 3d;
            Assert.Equal(1d, x * x + y * y, RhinoMath.SqrtEpsilon);
            Assert.True(x < 0d && y > 0d);
        }, iter: 12);

    [Fact]
    public async Task ASecondHarmonicTracesOneEllipseWithoutRetracingItsPerimeter() {
        AnalyticCurve.Harmonic wave = AnalyticCurve.Harmonic.Validated([(2, new(5, 0, 0), new(0, 3, 0))]).ThrowIfFail();
        using Curve path = await RhinoHost.RunAsync(new CurveForm.Analytic(wave).Run(ModelGrid.Model, Plane.WorldYZ).Bind(static shapes => shapes.Only));
        Assert.True(path.IsClosed);
        using AreaMassProperties area = AreaMassProperties.Compute(path);
        Assert.Equal(15d * double.Pi, area.Area, 10d * double.Pi * ModelGrid.Model.Absolute);
        using NurbsCurve ellipse = new Ellipse(Plane.WorldYZ, 5d, 3d).ToNurbsCurve();
        Assert.Equal(ellipse.GetLength(), path.GetLength(), double.Tau * ModelGrid.Model.Absolute);
    }

    [Fact]
    public async Task ANonfiniteSecondSpanInvalidatesTheEntireTrace() {
        CurveForm.Function trace = new(static t => new Point3d(t, t <= 2d ? t * t : double.NaN, 0d), new Interval(-1d, 5d)) { Breaks = [2d] };
        _ = await Expect.FailReasonAsync(trace.Run(ModelGrid.Model, Plane.WorldXY), RhinoReason.Invalid);
    }

    [Theory]
    [InlineData(double.Pi / 2d - 0.01d)]
    [InlineData(double.Pi + 0.01d)]
    public async Task ACloudRefusesBulgesOutsideAQuarterToAHalfTurn(double angle) {
        using ArcCurve boundary = new(new Circle(Plane.WorldXY, 5d));
        _ = await Expect.FailReasonAsync(new CurveEdit.RevisionCloud(angle) { Arcs = Some(12) }.Run(ModelGrid.Model, boundary), RhinoReason.OutOfRange);
    }

    [Fact]
    public async Task EndpointJointsUseTransitiveClustersInFirstEncounterOrder() {
        double tolerance = ModelGrid.Model.Absolute;
        using LineCurve first = new(Point3d.Origin, new Point3d(0d, 10d * tolerance, 0d));
        using LineCurve separate = new(new Point3d(2d * tolerance, 0d, 0d), new Point3d(0d, 20d * tolerance, 0d));
        using LineCurve beyondFirst = new(new Point3d(1.5d * tolerance, 0d, 0d), new Point3d(0d, 30d * tolerance, 0d));
        using LineCurve bridge = new(new Point3d(0.75d * tolerance, 0d, 0d), new Point3d(0d, 40d * tolerance, 0d));
        TopologyGraph graph = await RhinoHost.RunAsync(new TopologySource.OfCurves([first, separate, beyondFirst, bridge]).Graph(ModelGrid.Model, Adjacency.Primal));
        Assert.Equal([0, 1, 2, 3, 4], graph.Graph.Vertices);
        Assert.Equal([(0, 1, 0), (0, 2, 1), (0, 3, 2), (0, 4, 3)], graph.Graph.Edges.OrderBy(static edge => edge.Tag).Select(static edge => (edge.Source, edge.Target, edge.Tag)));
    }

    [Fact]
    public void JetAndLengthResolveDifferentAddressesToTheSamePhysicalStation()
        => ModelGrid.Size.Select(Gen.OneOf(ModelGrid.Fraction, Gen.Const(0d), Gen.Const(1d)), ModelGrid.Rigid,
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
                Assert.InRange((station.Tangent - tangent).Length, 0d, RhinoMath.SqrtEpsilon);
                Assert.Equal(2, station.Derivatives.Count);
                Assert.InRange((station.Derivatives[0] - length / 8d * tangent).Length, 0d, RhinoMath.SqrtEpsilon);
                Assert.InRange(station.Derivatives[1].Length + station.Curvature.Length, 0d, RhinoMath.SqrtEpsilon);
                Assert.Equal(fraction * length, line.LengthAt(address).ThrowIfFail(), ModelGrid.Model.Absolute);
            });

    [Fact]
    public void CubicMomentCurveJetReportsItsNonzeroCurvatureAndTorsion() {
        using NurbsCurve cubic = NurbsCurve.Create(
            periodic: false, 3, [Point3d.Origin, new Point3d(1d / 3d, 0d, 0d), new Point3d(2d / 3d, 1d / 3d, 0d), new Point3d(1d, 1d, 1d)]);
        cubic.Domain = new Interval(0d, 1d);
        CurvePoint station = cubic.At(new CurveAddress.Along(CurveMeasure.Parameter, 0.5), 3).ThrowIfFail();
        RhinoHost.PointsClose(new Point3d(0.5, 0.25, 0.125), station.Point, RhinoMath.SqrtEpsilon);
        Assert.Equal(48d / 61d, station.Torsion, RhinoMath.SqrtEpsilon);
        Assert.Equal(32d * Math.Sqrt(61d) / Math.Pow(41d, 1.5), station.Curvature.Length, RhinoMath.SqrtEpsilon);
        Assert.Equal(3, station.Derivatives.Count);
        Assert.InRange((station.Derivatives[2] - new Vector3d(0d, 0d, 6d)).Length, 0d, RhinoMath.SqrtEpsilon);
    }

    [Theory]
    [InlineData(-0.001)]
    [InlineData(1.001)]
    public void NormalizedLengthOutsideEitherEndFailsAsOutOfRange(double fraction) {
        using LineCurve line = new(Point3d.Origin, new Point3d(8d, 2d, 0d));
        Assert.Equal(RhinoReason.OutOfRange, line.Parameter(new CurveAddress.Along(CurveMeasure.NormalizedLength, fraction)).RequireFailure().Single<Fault<RhinoReason>>().Reason);
    }

    [Fact]
    public void SegmentAddressesUseLocalParametersAndAccumulateEarlierLengths() {
        using PolyCurve curve = new();
        Assert.True(curve.Append(new Line(Point3d.Origin, new Point3d(3d, 0d, 0d))));
        Assert.True(curve.Append(new Line(new Point3d(3d, 0d, 0d), new Point3d(3d, 6d, 0d))));
        using Curve? held = curve.SegmentCurve(1);
        Curve segment = Assert.IsType<Curve>(held, exactMatch: false);
        CurveAddress at = new CurveAddress.OnSegment(1, segment.Domain.ParameterAt(0.25));
        CurvePoint station = curve.At(at, 1).ThrowIfFail();
        RhinoHost.PointsClose(new Point3d(3d, 1.5, 0d), station.Point, ModelGrid.Model.Absolute);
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

    [Fact]
    public async Task ClosedRectangleChamfersAllFourCornersIncludingItsOriginalSeam() {
        using Curve rectangle = new PolylineCurve([Point3d.Origin, new Point3d(8d, 0d, 0d), new Point3d(8d, 5d, 0d), new Point3d(0d, 5d, 0d), Point3d.Origin]);
        using Curve chamfered = await RhinoHost.RunAsync(new CurveEdit.ChamferCorners(1d, 2d).Run(ModelGrid.Model, rectangle).Bind(static made => made.Only));
        Assert.True(chamfered.IsValidWithLog(out string log), log);
        Assert.True(chamfered.IsClosed);
        Assert.Equal(26d - 4d * (3d - Math.Sqrt(5d)), chamfered.GetLength(), ModelGrid.Model.Absolute);
        Assert.All(
            new Point3d[] { new(2d, 0d, 0d), new(7d, 0d, 0d), new(8d, 2d, 0d), new(8d, 4d, 0d), new(6d, 5d, 0d), new(1d, 5d, 0d), new(0d, 3d, 0d), new(0d, 1d, 0d) },
            point => OnCurve(chamfered, point));
        Assert.True(chamfered.ClosestPoint(Point3d.Origin, out double nearest));
        Assert.Equal(2d / Math.Sqrt(5d), chamfered.PointAt(nearest).DistanceTo(Point3d.Origin), ModelGrid.Model.Absolute);
        Assert.Equal(26d, rectangle.GetLength(), ModelGrid.Model.Absolute);
    }

    [Theory]
    [InlineData(1d)]
    [InlineData(1.5)]
    public async Task AdjacentChamfersTouchingOrOverlappingFailAsOutOfRange(double before) {
        using Curve path = new PolylineCurve([Point3d.Origin, new Point3d(4d, 0d, 0d), new Point3d(4d, 2d, 0d), new Point3d(8d, 2d, 0d)]);
        Fault<RhinoReason> fault = (await new CurveEdit.ChamferCorners(before, 1d).Stepped(ModelGrid.Model).Run(path).RequireFailureAsync()).Single<Fault<RhinoReason>>();
        Assert.Equal((Some(RhinoReason.OutOfRange), Some(1)), (fault.Reason, fault.Index));
    }

    [Fact]
    public async Task CircularRibbonOffsetWithoutSweepsPreservesItsPlaneAndOffsetsOutwardsByTheRequestedDistance() {
        using ArcCurve circle = new(new Circle(4d));
        using OffsetCurves ribbon = await RhinoHost.RunAsync(
            new CurveOffset.Ribbon(Vector3d.ZAxis, new OffsetReach.Through(new Point3d(5d, 0d, 0d))) { BlendRadius = 1d }.Run(ModelGrid.Model, circle));
        Curve offset = Assert.Single(ribbon.Values);
        Assert.True(offset.IsClosed);
        Assert.Collection(
            ribbon.Rails,
            static rail => Assert.Equal(8d * Math.PI, rail.GetLength(), 8d * ModelGrid.Model.Absolute),
            static rail => Assert.Equal(10d * Math.PI, rail.GetLength(), 8d * ModelGrid.Model.Absolute));
        Assert.Equal(10d * Math.PI, offset.GetLength(), 8d * ModelGrid.Model.Absolute);
        Assert.All(Enumerable.Range(0, 8), at => OnCurve(offset, new Point3d(5d * Math.Cos(at * Math.PI / 4d), 5d * Math.Sin(at * Math.PI / 4d), 0d)));
    }

    [Fact]
    public async Task ThreeTangenciesLocateTheIncenterOfAThreeFourFiveTriangle() {
        using LineCurve a = new(Point3d.Origin, new Point3d(4d, 0d, 0d));
        using LineCurve b = new(new Point3d(4d, 0d, 0d), new Point3d(0d, 3d, 0d));
        using LineCurve c = new(new Point3d(0d, 3d, 0d), Point3d.Origin);
        CurvePick first = new(a, a.Domain.ParameterAt(0.25d));
        CurvePick second = new(b, b.Domain.ParameterAt(0.6d));
        CurvePick third = new(c, c.Domain.ParameterAt(2d / 3d));
        using Shapes<Curve> made = await RhinoHost.RunAsync(new CurveJoint.TangentCircle { Third = third }.Run(ModelGrid.Model, (first, second)));
        ArcCurve circle = Assert.IsType<ArcCurve>(Assert.Single(made.Values));
        Assert.Equal(1d, circle.Radius, ModelGrid.Model.Absolute);
        RhinoHost.PointsClose(new Point3d(1d, 1d, 0d), circle.Arc.Center, ModelGrid.Model.Absolute);
    }

    [Fact]
    public async Task InvoluteRejectsEvenASingleKinkAtAClosedSeam() {
        using NurbsCurve loop = NurbsCurve.Create(periodic: false, 3, [Point3d.Origin, new Point3d(3d, 0d, 0d), new Point3d(0d, 3d, 0d), Point3d.Origin]);
        Assert.Equal(RhinoReason.Invalid, (await new CurveEdit.Involute(loop.Domain.Mid).Run(ModelGrid.Model, loop).RequireFailureAsync()).Single<Fault<RhinoReason>>().Reason);
    }

    [Fact]
    public async Task EvoluteRejectsACubicWithAnInteriorInflection() {
        using NurbsCurve cubic = NurbsCurve.Create(periodic: false, 3, [new Point3d(-3d, 0d, 0d), new Point3d(-1d, 1d, 0d), new Point3d(1d, 0d, 0d), new Point3d(3d, 3d, 0d)]);
        Assert.Equal(RhinoReason.Invalid, (await new CurveEdit.Evolute().Run(ModelGrid.Model, cubic).RequireFailureAsync()).Single<Fault<RhinoReason>>().Reason);
    }

    [Fact]
    public async Task TheRationalWeightBendsAQuadraticIntoAQuarterCircle() {
        RationalQuadratic quarter = RationalQuadratic.Rho(new(2d, 0d, 0d), new(2d, 2d, 0d), new(0d, 2d, 0d), ConicRho.Validated(Math.Sqrt(2d) - 1d).ThrowIfFail()).ThrowIfFail();
        Plane frame = new(new Point3d(5d, 3d, -2d), Vector3d.ZAxis, Vector3d.XAxis);
        using Curve arc = await RhinoHost.RunAsync(new CurveForm.Conic(quarter).Run(ModelGrid.Model, frame).Bind(static made => made.Only));
        Assert.Equal(Math.PI, arc.GetLength(), ModelGrid.Model.Absolute);
        OnCurve(arc, frame.PointAt(Math.Sqrt(2d), Math.Sqrt(2d)));
    }

    [Fact]
    public async Task HermiteLoweringJoinsSpansAndIntersectsTheirStationsWithPrescribedTangents() {
        HermiteSpline spline = HermiteSpline.Through([
            (new(0d, 0d, 0d), new(1d, 0d, 0d), new(3d, 0d, 0d)),
            (new(3d, 2d, 0d), new(0d, 3d, 0d), new(0d, 6d, 0d)),
            (new(5d, 4d, 0d), new(2d, 0d, 0d), new(1d, 0d, 0d)),
        ]).ThrowIfFail();
        using Curve curve = await RhinoHost.RunAsync(new CurveForm.Hermite(spline).Run(ModelGrid.Model, Plane.WorldXY).Bind(static made => made.Only));
        Assert.True(curve.IsValidWithLog(out string log), log);
        RhinoHost.PointsClose(Point3d.Origin, curve.PointAtStart, ModelGrid.Model.Absolute);
        RhinoHost.PointsClose(new Point3d(5d, 4d, 0d), curve.PointAtEnd, ModelGrid.Model.Absolute);
        Assert.True(curve.ClosestPoint(new Point3d(3d, 2d, 0d), out double join));
        RhinoHost.PointsClose(new Point3d(3d, 2d, 0d), curve.PointAt(join), ModelGrid.Model.Absolute);
        Assert.InRange((curve.TangentAt(join) - Vector3d.YAxis).Length, 0d, RhinoMath.SqrtEpsilon);
    }

    [Fact]
    public async Task RecognizingAnArcPreservesItsOpenSweepWhenRebuilt() {
        using ArcCurve curve = new(new Arc(new Circle(new Point3d(4, 7, -2), 9d), Math.PI / 3d));

        RecognizedCurve.Arcuate shape = Assert.IsType<RecognizedCurve.Arcuate>(Assert.Single(RecognizedCurve.Of(ModelGrid.Model, curve).ToSeq()));
        using Curve lowered = await RhinoHost.RunAsync(Assert.Single(shape.ToCurve().ToSeq()));

        Assert.Equal(Math.PI / 3d, shape.Value.Angle, ModelGrid.Model.Angle);
        Assert.Equal(3d * Math.PI, lowered.GetLength(), ModelGrid.Model.Absolute);
        Assert.False(lowered.IsClosed);
        RhinoHost.PointsClose(new Point3d(13, 7, -2), lowered.PointAtStart, ModelGrid.Model.Absolute);
        RhinoHost.PointsClose(new Point3d(8.5, 7 + 4.5 * Math.Sqrt(3d), -2), lowered.PointAtEnd, ModelGrid.Model.Absolute);
    }

    public static TheoryData<double, double, int> InvalidBreaks => new() {
        { 0d, 3d, 0 },
        { -1d, 3d, 0 },
        { 2d, 2d, 1 },
        { 2d, 1d, 1 },
        { 2d, 5d, 1 },
        { 2d, double.NaN, 1 },
    };

    [Theory]
    [MemberData(nameof(InvalidBreaks))]
    public async Task FunctionBreaksMustIncreaseStrictlyInsideTheDomain(double first, double second, int index) {
        CurveForm.Function graph = new(static t => new Point3d(t, t * t, 0), new Interval(0, 5)) { Breaks = [first, second] };
        Fault<RhinoReason> fault = await Expect.FailReasonAsync(graph.Run(ModelGrid.Model, Plane.WorldXY), RhinoReason.OutOfRange);
        Assert.Equal(Some(index), fault.Index);
    }

    [Fact]
    public Task ARevisionCloudDividesThePerimeterIntoTheRequestedNumberOfEqualBulges()
        => Gen.Int[5, 15].Select(Gen.Int[95, 170], Gen.Int[4, 20]).SampleAsync(static async (count, degrees, radius) => {
            Plane plane = new(new Point3d(3, -4, 9), Vector3d.YAxis, Vector3d.ZAxis);
            double angle = double.DegreesToRadians(degrees);
            using ArcCurve border = new(new Circle(plane, radius));
            using Curve cloud = await RhinoHost.RunAsync(new CurveEdit.RevisionCloud(angle) { Arcs = Some(count) }
                .Run(ModelGrid.Model, border).Bind(static shapes => shapes.Only));
            double chord = 2d * radius * double.SinPi(1d / count);
            double arcLength = chord * angle / (2d * double.Sin(angle / 2d));
            Assert.True(cloud.IsClosed);
            Assert.Equal(count * arcLength, cloud.GetLength(), count * ModelGrid.Model.Absolute);
            Assert.All(Enumerable.Range(0, count), index => {
                Point3d join = cloud.PointAtNormalizedLength((double)index / count);
                Assert.InRange(double.Abs(plane.DistanceTo(join)), 0d, ModelGrid.Model.Absolute);
                Assert.Equal(radius, join.DistanceTo(plane.Origin), ModelGrid.Model.Absolute);
            });
        }, iter: 24);

    [Fact]
    public Task AReparameterizedPolycurveKeepsItsKinkAtTheSameFractionAlongTheDomain()
        => ModelGrid.Size.Select(ModelGrid.Size, ModelGrid.Fraction).SampleAsync(static async (width, height, fraction) => {
            using PolyCurve path = new();
            Assert.True(path.Append(new Line(Point3d.Origin, new Point3d(width, 0, 0))));
            Assert.True(path.Append(new Line(new Point3d(width, 0, 0), new Point3d(width, height, 0))));
            double seam = path.Domain.NormalizedParameterAt(path.SegmentDomain(1).T0);
            Point3d station = path.PointAt(path.Domain.ParameterAt(fraction));
            Interval span = new(-7, 3);
            using Curve moved = await RhinoHost.RunAsync(new CurveEdit.Reparameterize(span).Run(ModelGrid.Model, path).Bind(static made => made.Only));
            RhinoHost.PointsClose(new Point3d(width, 0, 0), moved.PointAt(span.ParameterAt(seam)), ModelGrid.Model.Absolute);
            RhinoHost.PointsClose(station, moved.PointAt(span.ParameterAt(fraction)), ModelGrid.Model.Absolute);
        });

    [Fact]
    public Task ACircularInvoluteUnwindsSignedLengthInBothDirections()
        => Gen.Int[2, 12].Select(Gen.Int[-120, 120]).SampleAsync(static async (radius, step) => {
            double delta = step / 100d;
            double start = double.Pi / 2d;
            using ArcCurve circle = new(new Circle(radius)) { Domain = new Interval(0, double.Tau) };
            using Curve unwound = await RhinoHost.RunAsync(new CurveEdit.Involute(start).Run(ModelGrid.Model, circle).Bind(static made => made.Only));
            (double sin, double cos) = double.SinCos(start + delta);
            OnCurve(unwound, new Point3d(radius * (cos + delta * sin), radius * (sin - delta * cos), 0));
        }, iter: 16);

    [Fact]
    public Task TheEvoluteOfAnEllipseStartsAtItsMajorAxisCenterOfCurvature()
        => Gen.Int[5, 15].Select(Gen.Int[2, 4]).SampleAsync(static async (major, minor) => {
            using NurbsCurve ellipse = new Ellipse(Plane.WorldXY, major, minor).ToNurbsCurve();
            using Curve evolute = await RhinoHost.RunAsync(new CurveEdit.Evolute().Run(ModelGrid.Model, ellipse).Bind(static made => made.Only));
            Point3d center = new(major - (double)minor * minor / major, 0, 0);
            RhinoHost.PointsClose(center, evolute.PointAtStart, ModelGrid.Model.Absolute);
        }, iter: 12);

    [Fact]
    public async Task OmittingTheArcCountMakesEachUnequalPolygonSideACloudChord() {
        Point3d[] corners = [Point3d.Origin, new(10, 0, 0), new(10, 6, 0), new(4, 9, 0), new(0, 6, 0), Point3d.Origin];
        using PolylineCurve outline = new(corners);
        double angle = double.Tau / 3d;
        using Curve cloud = await RhinoHost.RunAsync(new CurveEdit.RevisionCloud(angle).Run(ModelGrid.Model, outline).Bind(static made => made.Only));
        Assert.True(cloud.IsClosed);
        Assert.All(corners, corner => OnCurve(cloud, corner));
        double perimeter = corners.Zip(corners.Skip(1), static (start, end) => start.DistanceTo(end)).Sum();
        Assert.Equal(perimeter * angle / (2d * double.Sin(angle / 2d)), cloud.GetLength(), ModelGrid.Model.Absolute);
    }

    [Fact]
    public Task AQuarterEllipseReachesBothSemiaxesInTheChosenFrame()
        => ModelGrid.Frame.Select(Gen.Int[4, 10], Gen.Int[1, 3]).SampleAsync(static async (frame, major, minor) => {
            CurveForm.Elliptic quadrant = new(major, minor) { Angles = Some(new Interval(0, double.Pi / 2d)) };
            using Curve arc = await RhinoHost.RunAsync(quadrant.Run(ModelGrid.Model, frame).Bind(static pieces => pieces.Only));
            RhinoHost.PointsClose(frame.PointAt(major, 0), arc.PointAtStart, ModelGrid.Model.Absolute);
            RhinoHost.PointsClose(frame.PointAt(0, minor), arc.PointAtEnd, ModelGrid.Model.Absolute);
            OnCurve(arc, frame.PointAt(major / double.Sqrt(2d), minor / double.Sqrt(2d)));
        });

    [Fact]
    public async Task OverlappingAndRepeatedCuttersSplitOnceAtEachDistinctContact() {
        using LineCurve line = new(Point3d.Origin, new Point3d(13, 0, 0)) { Domain = new Interval(7, 33) };
        using LineCurve overlap = new(new Point3d(8, 0, 0), new Point3d(3, 0, 0));
        using LineCurve crossing = new(new Point3d(11, -1, 0), new Point3d(11, 1, 0));
        using Shapes<Curve> split = await RhinoHost.RunAsync(new CurveDivision.ByCurves([crossing, overlap, crossing]).Run(ModelGrid.Model, line));
        using Shapes<Curve> stations = await RhinoHost.RunAsync(
            new CurveDivision.AtStations(new Spacing.Parameters([29d, 13d, 23d])).Run(ModelGrid.Model, line));
        double[] cuts = [0, 3, 8, 11, 13];
        Assert.Equal(cuts.Length - 1, split.Values.Count);
        Assert.Equal(split.Values.Count, stations.Values.Count);
        Assert.All(split.Values, (piece, at) => {
            RhinoHost.PointsClose(new Point3d(cuts[at], 0, 0), piece.PointAtStart, ModelGrid.Model.Absolute);
            RhinoHost.PointsClose(new Point3d(cuts[at + 1], 0, 0), piece.PointAtEnd, ModelGrid.Model.Absolute);
            Assert.Equal(cuts[at + 1] - cuts[at], stations.Values[at].GetLength(), ModelGrid.Model.Absolute);
        });
    }

    [Fact]
    public async Task AJoinedChainKeepsTheOriginalIndicesAfterReversingTheMiddleSegment() {
        using LineCurve middle = new(new Point3d(7, 0, 0), new Point3d(3, 0, 0));
        using LineCurve last = new(new Point3d(7, 0, 0), new Point3d(7, 6, 0));
        using LineCurve separate = new(new Point3d(30, 0, 0), new Point3d(30, 2, 0));
        using LineCurve first = new(Point3d.Origin, new Point3d(3, 0, 0));
        using Shapes<Curve> joined = await RhinoHost.RunAsync(new CurveCombination.Joined().Run(ModelGrid.Model, [middle, separate, last, first]));
        Assert.Equal(2, joined.Values.Count);
        Assert.Equal(2, joined.Sources.Count);
        int chain = Assert.Single(Enumerable.Range(0, 2), index => joined.Values[index].GetLength() > 2.5d);
        Assert.Equal(13d, joined.Values[chain].GetLength(), ModelGrid.Model.Absolute);
        Assert.Equal([0, 2, 3], joined.Sources[chain].Order());
        Assert.Equal(Seq(1), joined.Sources[1 - chain]);
        Assert.Equal(new Point3d(7, 0, 0), middle.PointAtStart);
    }

    [Fact]
    public async Task ABlendWithBulgesCannotDiscardTheSecondContinuity() {
        using LineCurve a = new(Point3d.Origin, new Point3d(2, 0, 0));
        using LineCurve b = new(new Point3d(3, 1, 0), new Point3d(3, 4, 0));
        CurveJoint.Blend blend = new(BlendContinuity.Tangency, BlendContinuity.Curvature) { Bulges = Some((1d, 2d)) };
        _ = await Expect.FailReasonAsync(blend.Run(ModelGrid.Model, (new(a, a.Domain.T1), new(b, b.Domain.T0))), RhinoReason.Unsupported);
    }

    [Fact]
    public async Task AChainSuspendedBetweenEqualHeightsReportsItsAnalyticSagAndLength() {
        const double Scale = 5d;
        CurveFit.Catenary chain = new(-Vector3d.ZAxis, new CatenaryShape.Parameter(Scale));
        using Shapes<Curve> result = await RhinoHost.RunAsync(chain.Run(ModelGrid.Model, [new(-5, 0, 7), new(5, 0, 7)]));
        Finding.Catenary fit = Assert.Single(result.Findings.OfType<Finding.Catenary>());
        double sag = Scale * (double.Cosh(1d) - 1d);
        double length = 2d * Scale * double.Sinh(1d);
        Assert.Equal(length, fit.Length, ModelGrid.Model.Absolute);
        Assert.Equal(sag, double.Abs(7d - fit.Apex.Z), ModelGrid.Model.Absolute);
        RhinoHost.PointsClose(new Point3d(0, 0, fit.Apex.Z), fit.Apex, ModelGrid.Model.Absolute);
        Assert.Equal(length, Assert.Single(result.Values).GetLength(), ModelGrid.Model.Absolute);
    }

    [Fact]
    public void EccentricCirclesReportBothDistanceExtremaOnTheCorrectDomains() {
        using ArcCurve outer = new(new Circle(8d)) { Domain = new Interval(12, 19) };
        using ArcCurve inner = new(new Circle(new Point3d(0, 2, 0), 3d)) { Domain = new Interval(-9, -2) };
        Assert.True(inner.Reverse());
        CurveComparison comparison = CurveComparison.Of(ModelGrid.Model, outer, inner).ThrowIfFail();
        Assert.False(comparison.SameDirection);
        Assert.Equal(3d, comparison.Minimum.Distance, ModelGrid.Model.Absolute);
        Assert.Equal(7d, comparison.Maximum.Distance, ModelGrid.Model.Absolute);
        RhinoHost.PointsClose(new Point3d(0, 8, 0), outer.PointAt(comparison.Minimum.OnFirst), ModelGrid.Model.Absolute);
        RhinoHost.PointsClose(new Point3d(0, -1, 0), inner.PointAt(comparison.Maximum.OnSecond), ModelGrid.Model.Absolute);
    }

    private static void OnCurve(Curve curve, Point3d point) {
        Assert.True(curve.ClosestPoint(point, out double t));
        RhinoHost.PointsClose(point, curve.PointAt(t), ModelGrid.Model.Absolute);
    }
}
