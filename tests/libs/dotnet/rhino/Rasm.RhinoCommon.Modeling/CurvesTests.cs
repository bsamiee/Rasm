using CsCheck;
using Rasm.Geometry;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Analysis;
using Rasm.RhinoCommon.Modeling.Curves;
using Rhino;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests;

public sealed class CurvesTests {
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
        => ModelGrid.Size.Select(Gen.OneOf(ModelGrid.Fraction, Gen.Const(0d), Gen.Const(1d)), ModelGrid.Turn, ModelGrid.Offset)
            .Sample(static (length, fraction, turn, offset) => {
                Transform rigid = Transform.Translation(offset) * Transform.Rotation(turn.Angle, turn.Axis, Point3d.Origin);
                Point3d start = rigid * Point3d.Origin;
                Vector3d tangent = rigid * Vector3d.XAxis;
                using LineCurve line = new(start, start + length * tangent) { Domain = new Interval(-3d, 5d) };
                double parameter = -3d + 8d * fraction;
                Seq<CurveAddress> addresses = [
                    new CurveAddress.Along(CurveMeasure.Parameter, parameter),
                    new CurveAddress.Along(CurveMeasure.Length, fraction * length),
                    new CurveAddress.Along(CurveMeasure.NormalizedLength, fraction),
                ];
                Assert.All(addresses, address => {
                    CurvePoint station = line.At(address).ThrowIfFail();
                    Assert.Equal(parameter, station.Parameter, RhinoMath.SqrtEpsilon);
                    Assert.InRange(station.Point.DistanceTo(start + fraction * length * tangent), 0d, ModelGrid.Model.Absolute);
                    Assert.InRange((station.Tangent - tangent).Length, 0d, RhinoMath.SqrtEpsilon);
                    Assert.Equal(2, station.Derivatives.Count);
                    Assert.InRange((station.Derivatives[0] - length / 8d * tangent).Length, 0d, RhinoMath.SqrtEpsilon);
                    Assert.InRange(station.Derivatives[1].Length + station.Curvature.Length, 0d, RhinoMath.SqrtEpsilon);
                    Assert.Equal(fraction * length, line.LengthAt(address).ThrowIfFail(), ModelGrid.Model.Absolute);
                });
            });

    [Fact]
    public void CubicMomentCurveJetReportsItsNonzeroCurvatureAndTorsion() {
        using NurbsCurve? created = NurbsCurve.Create(
            periodic: false, 3, [Point3d.Origin, new Point3d(1d / 3d, 0d, 0d), new Point3d(2d / 3d, 1d / 3d, 0d), new Point3d(1d, 1d, 1d)]);
        NurbsCurve cubic = Assert.IsType<NurbsCurve>(created);
        cubic.Domain = new Interval(0d, 1d);
        CurvePoint station = cubic.At(new CurveAddress.Along(CurveMeasure.Parameter, 0.5), 3).ThrowIfFail();
        Assert.InRange(station.Point.DistanceTo(new Point3d(0.5, 0.25, 0.125)), 0d, RhinoMath.SqrtEpsilon);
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
        Assert.InRange(station.Point.DistanceTo(new Point3d(3d, 1.5, 0d)), 0d, ModelGrid.Model.Absolute);
        Assert.Equal(4.5, curve.LengthAt(at).ThrowIfFail(), ModelGrid.Model.Absolute);
        Assert.Equal(RhinoReason.OutOfRange, curve.Parameter(new CurveAddress.OnSegment(2, 0d)).RequireFailure().Single<Fault<RhinoReason>>().Reason);
        Assert.Equal(RhinoReason.Mismatched, segment.Parameter(new CurveAddress.OnSegment(0, 0d)).RequireFailure().Single<Fault<RhinoReason>>().Reason);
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
        CurvePick first = new(a, a.Parameter(new CurveAddress.Along(CurveMeasure.Length, 1d)).ThrowIfFail());
        CurvePick second = new(b, b.Parameter(new CurveAddress.Along(CurveMeasure.Length, 3d)).ThrowIfFail());
        CurvePick third = new(c, c.Parameter(new CurveAddress.Along(CurveMeasure.Length, 2d)).ThrowIfFail());
        using Shapes<Curve> made = await RhinoHost.RunAsync(new CurveJoint.TangentCircle { Third = third }.Run(ModelGrid.Model, (first, second)));
        ArcCurve circle = Assert.IsType<ArcCurve>(Assert.Single(made.Values));
        Assert.Equal(1d, circle.Radius, ModelGrid.Model.Absolute);
        Assert.InRange(circle.Arc.Center.DistanceTo(new Point3d(1d, 1d, 0d)), 0d, ModelGrid.Model.Absolute);
    }

    [Fact]
    public async Task InvoluteRejectsEvenASingleKinkAtAClosedSeam() {
        using NurbsCurve? created = NurbsCurve.Create(periodic: false, 3, [Point3d.Origin, new Point3d(3d, 0d, 0d), new Point3d(0d, 3d, 0d), Point3d.Origin]);
        NurbsCurve loop = Assert.IsType<NurbsCurve>(created);
        Assert.True(loop.IsClosed);
        Assert.Equal(RhinoReason.Invalid, (await new CurveEdit.Involute(loop.Domain.Mid).Run(ModelGrid.Model, loop).RequireFailureAsync()).Single<Fault<RhinoReason>>().Reason);
    }

    [Fact]
    public async Task EvoluteRejectsACubicWithAnInteriorInflection() {
        using NurbsCurve cubic = NurbsCurve.Create(periodic: false, 3, [new Point3d(-3d, 0d, 0d), new Point3d(-1d, 1d, 0d), new Point3d(1d, 0d, 0d), new Point3d(3d, 3d, 0d)]);
        Assert.Equal(RhinoReason.Invalid, (await new CurveEdit.Evolute().Run(ModelGrid.Model, cubic).RequireFailureAsync()).Single<Fault<RhinoReason>>().Reason);
    }

    [Fact]
    public async Task TheRationalWeightBendsAQuadraticIntoAQuarterCircle() {
        RationalQuadratic quarter = RationalQuadratic.Rho(new(2d, 0d, 0d), new(2d, 2d, 0d), new(0d, 2d, 0d), ConicRho.Validated(Math.Sqrt(2d) - 1d).ThrowIfFail());
        Plane frame = new(new Point3d(5d, 3d, -2d), Vector3d.ZAxis, Vector3d.XAxis);
        using Curve arc = await RhinoHost.RunAsync(new CurveForm.Conic(quarter).Run(ModelGrid.Model, frame).Bind(static made => made.Only));
        Assert.Equal(Math.PI, arc.GetLength(), ModelGrid.Model.Absolute);
        OnCurve(arc, frame.PointAt(Math.Sqrt(2d), Math.Sqrt(2d)));
    }

    [Fact]
    public async Task HermiteLoweringJoinsSpansAndIntersectsTheirStationsWithPrescribedTangents() {
        HermiteSpline spline = HermiteSpline.Through([
            new(new(0d, 0d, 0d), new(1d, 0d, 0d), new(3d, 0d, 0d)),
            new(new(3d, 2d, 0d), new(0d, 3d, 0d), new(0d, 6d, 0d)),
            new(new(5d, 4d, 0d), new(2d, 0d, 0d), new(1d, 0d, 0d)),
        ]).ThrowIfFail();
        using Curve curve = await RhinoHost.RunAsync(new CurveForm.Hermite(spline).Run(ModelGrid.Model, Plane.WorldXY).Bind(static made => made.Only));
        Assert.True(curve.IsValidWithLog(out string log), log);
        Assert.InRange(curve.PointAtStart.DistanceTo(Point3d.Origin), 0d, ModelGrid.Model.Absolute);
        Assert.InRange(curve.PointAtEnd.DistanceTo(new Point3d(5d, 4d, 0d)), 0d, ModelGrid.Model.Absolute);
        Assert.True(curve.ClosestPoint(new Point3d(3d, 2d, 0d), out double join));
        Assert.InRange(curve.PointAt(join).DistanceTo(new Point3d(3d, 2d, 0d)), 0d, ModelGrid.Model.Absolute);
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
        Assert.InRange(lowered.PointAtStart.DistanceTo(new Point3d(13, 7, -2)), 0d, ModelGrid.Model.Absolute);
        Assert.InRange(lowered.PointAtEnd.DistanceTo(new Point3d(8.5, 7 + 4.5 * Math.Sqrt(3d), -2)), 0d, ModelGrid.Model.Absolute);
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
            Assert.InRange(moved.PointAt(span.ParameterAt(seam)).DistanceTo(new Point3d(width, 0, 0)), 0d, ModelGrid.Model.Absolute);
            Assert.InRange(moved.PointAt(span.ParameterAt(fraction)).DistanceTo(station), 0d, ModelGrid.Model.Absolute);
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
            Assert.InRange(evolute.PointAtStart.DistanceTo(center), 0d, ModelGrid.Model.Absolute);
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

    private static void OnCurve(Curve curve, Point3d point) {
        Assert.True(curve.ClosestPoint(point, out double t));
        Assert.InRange(curve.PointAt(t).DistanceTo(point), 0d, ModelGrid.Model.Absolute);
    }
}
