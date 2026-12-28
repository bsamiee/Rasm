using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using CsCheck;
using Rasm.RhinoCommon.Modeling.Curves;
using Rasm.RhinoCommon.Modeling.Placement;
using Rasm.RhinoCommon.Modeling.Surfaces;
using Rhino;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Surfaces;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class SweepTests {

    // --- [EXTRUSIONS_AND_REVOLUTIONS]

    [Fact]
    public Task AnObliqueTwoSidedSweepDoublesNormalHeightAndKeepsTheProfileCentered()
        => ModelGrid.Size.Select(ModelGrid.Size, ModelGrid.Size, ModelGrid.Size).SampleAsync(static async (width, depth, run, rise) => {
            using PolylineCurve profile = new(new Rectangle3d(Plane.WorldXY, width, depth).ToPolyline());
            GeometryEdit.Extrude sweep = new(new Vector3d(run, 0, rise)) { BothSides = true };
            using Brep prism = Assert.IsType<Brep>(await RhinoHost.RunAsync(sweep.Run<GeometryBase>(ModelGrid.Model, profile)));
            using VolumeMassProperties? mass = VolumeMassProperties.Compute(prism);
            Assert.NotNull(mass);
            Assert.True(prism.IsSolid);
            Assert.Equal(width * depth * 2d * rise, mass.Volume, prism.GetArea() * ModelGrid.Model.Absolute);
            RhinoHost.PointsClose(new Point3d(width / 2d, depth / 2d, 0), mass.Centroid, ModelGrid.Model.Absolute);
            Assert.Equal(Point3d.Origin, profile.PointAtStart);
        }, iter: 16);

    [Fact]
    public async Task TwoSidedExtrusionCannotSilentlyDiscardATaper() {
        using ArcCurve profile = new(new Circle(3d));
        GeometryEdit.Extrude sweep = new(4d * Vector3d.ZAxis) { BothSides = true, Taper = Some(new Taper(0.1d)) };
        _ = await Expect.FailReasonAsync(sweep.Run<GeometryBase>(ModelGrid.Model, profile), RhinoReason.Unsupported);
    }

    [Fact]
    public async Task ARevolutionCannotIgnoreAnAngleOnARailOrScaleHeightWithoutOne() {
        using ArcCurve rail = new(new Circle(4d));
        using LineCurve profile = new(new Point3d(4, 0, 0), new Point3d(2, 0, 3));
        Line axis = new(Point3d.Origin, new Point3d(0, 0, 3));
        Sweep.Revolved guided = new(axis) { Rail = Some<Curve>(rail) };
        await Assert.AllAsync([
            guided with { Angles = Interval.Unset },
            guided with { Angles = new Interval(1, double.Tau + 1) },
            guided with { Angles = new Interval(0, 2 * double.Tau) },
            guided with { Angles = new Interval(0, double.Pi) },
            new Sweep.Revolved(axis) { ScaleHeight = true },
        ], async request => {
            _ = await Expect.FailReasonAsync(request.Run(ModelGrid.Model, [profile]), RhinoReason.Unsupported);
        });
    }

    // --- [FRAMES]

    [Theory]
    [InlineData(0d)]
    [InlineData(double.NaN)]
    public async Task ARoadlikeFrameCannotSubstituteWorldUpForAMissingDirection(double z) {
        using LineCurve path = new(Point3d.Origin, new Point3d(8, 0, 0));
        using LineCurve profile = new(Point3d.Origin, new Point3d(0, 2, 0));
        Rail rail = new Rail.Roadlike(path, new Vector3d(0, 0, z));
        _ = await Expect.FailReasonAsync(new Sweep.OnRail(rail).Run(ModelGrid.Model, [profile]), RhinoReason.Invalid);
    }

    [Fact]
    public async Task ASegmentedSweepTurnsWithTheFaceNormalEvenAlongAStraightEdge() {
        Point3d end = new(12, 0, 0);
        using Brep sheet = Brep.CreateFromCornerPoints(Point3d.Origin, end, new Point3d(12, 0, 6), new Point3d(0, 6, 0), ModelGrid.Model.Absolute);
        Assert.NotNull(sheet);
        BrepEdge edge = Assert.Single(sheet.Edges, edge => edge.PointAtStart == Point3d.Origin && edge.PointAtEnd == end);
        using LineCurve section = new(Point3d.Origin, new Point3d(0, 0, 2));
        Sweep.OnRail sweep = new(Rail.Along(edge).ThrowIfFail()) { RefitRail = false };
        using Shapes<Brep> swept = await RhinoHost.RunAsync(sweep.Run(ModelGrid.Model, [section]));
        Point3d tip = end - 2d * Vector3d.YAxis;
        Assert.Contains(swept.Values.AsEnumerable().SelectMany(static piece => piece.Vertices), vertex => vertex.Location.DistanceTo(tip) <= ModelGrid.Model.Absolute);
    }

    [Fact]
    public async Task TangencyCannotBeInferredFromAnEdgeWithoutAnAdjacentFace() {
        using LineCurve first = new(Point3d.Origin, new Point3d(0, 0, 8));
        using LineCurve second = new(new Point3d(4, 0, 0), new Point3d(4, 0, 8));
        using LineCurve lower = new(first.PointAtStart, second.PointAtStart);
        using Brep wire = new();
        BrepEdge edge = wire.Edges.Add(wire.Curves3D.Add(second));
        Sweep.OnRails sweep = new(first, new BoundaryCurve(edge) { Continuity = BlendContinuity.Tangency });
        Fault<RhinoReason> failure = await Expect.FailReasonAsync(sweep.Run(ModelGrid.Model, [lower]), RhinoReason.Missing);
        Assert.Equal(Some(1), failure.Index);
    }

    // --- [STATIONS]

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public async Task StationsOnADocumentEdgeAreEvaluatedOnRhinosThreadEvenFromAWorker() {
        using Brep box = new Box(new BoundingBox(0, 0, 0, 4, 6, 8)).ToBrep();
        Assert.NotNull(box);
        using ArcCurve profile = new(new Circle(1d));
        Atom<Option<bool>> sampled = Atom(Option<bool>.None);
        Func<double, double> scale = _ => {
            sampled.Swap(static _ => Some(RhinoApp.IsOnMainThread));
            return double.NaN;
        };
        Fin<Shapes<Brep>> result = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from id in IO.lift(() => doc.Objects.AddBrep(box))
            let brep = Assert.IsType<Brep>(doc.Objects.FindGeometry(id))
            let sweep = new Sweep.OnRail(brep.Edges[0])
            from started in Session.Detached(sweep.Run(ModelGrid.Model, [(profile, Plane.WorldXY, new Spacing.Count(2), new LawPlacement { Scale = scale })]))
            from outcome in IO.liftAsync(() => started)
            select outcome));
        _ = Expect.FailedReason(result, RhinoReason.Invalid);
        Assert.Equal(Some(value: true), sampled.Value);
    }

    [Fact]
    public async Task AStationOnTheWrongDomainReportsItsProfileBeforeSweepConstruction() {
        using LineCurve path = new(new Line(Point3d.Origin, new Point3d(0, 0, 8)), 10d, 18d);
        using LineCurve upper = new(new Point3d(-3, 0, 6), new Point3d(3, 0, 6));
        using LineCurve lower = new(new Point3d(-2, 0, 2), new Point3d(2, 0, 2));
        Sweep.OnRail sweep = new(path);
        Fault<RhinoReason> fault = await Expect.FailReasonAsync(sweep.Run(ModelGrid.Model, [(upper, 16d), (lower, 0.25d)]), RhinoReason.OutOfRange);
        Assert.Equal(Some(1), fault.Index);
    }

    [Fact]
    public async Task AProfileWithoutAPlaceIsNamedBesideOneThatHasIt() {
        using LineCurve left = new(Point3d.Origin, new Point3d(0, 0, 8));
        using LineCurve right = new(new Point3d(4, 0, 0), new Point3d(4, 0, 8));
        using LineCurve lower = new(left.PointAtStart, right.PointAtStart);
        using LineCurve upper = new(left.PointAtEnd, right.PointAtEnd);
        Fault<RhinoReason> fault = await Expect.FailReasonAsync(
            new Sweep.OnRails(left, right).Run(ModelGrid.Model, [(lower, left.Domain.T0, right.Domain.T0), upper]), RhinoReason.Mismatched);
        Assert.Equal(Some(1), fault.Index);
    }

    [Fact]
    public Task PairedStationsReportTheOffendingProfileOnEitherRailsOwnDomain()
        => Gen.Int[1, 100].Select(Gen.Int[2, 8], Gen.Bool, Gen.Bool).SampleAsync(static async (offset, count, first, before) => {
            Interval a = new(-offset - 8, -offset);
            Interval b = new(offset, offset + 12);
            using LineCurve left = new(new Line(Point3d.Origin, new Point3d(0, 0, 8)), a.T0, a.T1);
            using LineCurve right = new(new Line(new Point3d(4, 0, 0), new Point3d(4, 0, 8)), b.T0, b.T1);
            using LineCurve section = new(left.PointAtStart, right.PointAtStart);
            int bad = count / 2;
            double outside = before ? -0.25d : 1.25d;
            Seq<(double First, double Second)> pairs = toSeq(Enumerable.Range(0, count)).Map(index => {
                double t = index / (count - 1d);
                return (a.ParameterAt(first && index == bad ? outside : t), b.ParameterAt(!first && index == bad ? outside : t));
            });
            Fault<RhinoReason> fault = await Expect.FailReasonAsync(new Sweep.OnRails(left, right).Run(
                ModelGrid.Model, pairs.Map(pair => new SurfaceSection((section, new GeometryAddress(pair.First), new GeometryAddress(pair.Second))))), RhinoReason.OutOfRange);
            Assert.Equal(Some(bad), fault.Index);
        }, iter: 32);

    [Fact]
    public async Task ADrivingPatternThatPlacesNoSectionsRefusesTheSweep() {
        using LineCurve path = new(Point3d.Origin, new Point3d(0, 0, 8));
        using ArcCurve section = new(new Circle(2d));
        _ = await Expect.FailReasonAsync(new Sweep.OnRail(path).Run(
            ModelGrid.Model, [(section, Plane.WorldXY, new Spacing.Stations(CurveMeasure.Parameter, []), new LawPlacement())]), RhinoReason.Missing);
    }

    [Fact]
    public async Task ARailWithoutAProfileIsRefused() {
        using LineCurve path = new(Point3d.Origin, new Point3d(0, 0, 8));
        _ = await Expect.FailReasonAsync(new Sweep.OnRail(path).Run(ModelGrid.Model, []), RhinoReason.Missing);
    }

    // --- [PARTS]

    [Fact]
    public Task ParallelRailsSweptInPartsCoverTheStripBetweenTheDrawnSections()
        => ModelGrid.Size.Select(ModelGrid.Size).SampleAsync(static async (width, height) => {
            using LineCurve left = new(Point3d.Origin, new Point3d(0, 0, height));
            using LineCurve right = new(new Point3d(width, 0, 0), new Point3d(width, 0, height));
            using LineCurve lower = new(left.PointAtStart, right.PointAtStart);
            using LineCurve upper = new(left.PointAtEnd, right.PointAtEnd);
            Sweep.OnRails sweep = new(left, right) { InParts = true };
            using Shapes<Brep> strip = await RhinoHost.RunAsync(sweep.Run(ModelGrid.Model, [lower, upper]));
            Assert.Equal(width * height, strip.Values.AsEnumerable().Sum(static part => part.GetArea()), 2d * (width + height) * ModelGrid.Model.Absolute);
        }, iter: 12);

    [Fact]
    public async Task SplittingAtRailBreaksCannotSilentlyDropStationPairsOrFittingConstraints() {
        using LineCurve left = new(Point3d.Origin, new Point3d(0, 0, 8));
        using LineCurve right = new(new Point3d(4, 0, 0), new Point3d(4, 0, 8));
        using LineCurve lower = new(left.PointAtStart, right.PointAtStart);
        using LineCurve upper = new(left.PointAtEnd, right.PointAtEnd);
        Sweep.OnRails sweep = new(left, right) { InParts = true };
        Seq<SurfaceSection> drawn = [lower, upper];
        await Assert.AllAsync<(Sweep Request, Seq<SurfaceSection> Sections)>([
            (sweep, [(lower, left.Domain.T0, right.Domain.T0), (upper, left.Domain.T1, right.Domain.T1)]),
            (sweep, [Point3d.Origin, lower, upper]),
            (sweep, [lower, upper, right.PointAtEnd]),
            (sweep with { MaintainHeight = true }, drawn),
            (sweep with { AutoAdjust = false }, drawn),
            (sweep with { Fit = new CurveRebuild.Points(6) }, drawn),
            (sweep with { Slashes = [new Point2d(0.25d, 0.5d)] }, drawn),
            (sweep with { PreserveLastShape = true }, drawn),
        ], async row => {
            _ = await Expect.FailReasonAsync(row.Request.Run(ModelGrid.Model, row.Sections), RhinoReason.Unsupported);
        });
    }

    [Fact]
    public async Task ASubDSweepRefusesFrenetFrames() {
        using ArcCurve path = new(new Arc(Plane.WorldXY, 8d, double.Pi));
        using LineCurve profile = new(path.PointAtStart, path.PointAtStart + Vector3d.ZAxis);
        Sweep.OnRail sweep = new(new Rail.Frenet(path));
        _ = await Expect.FailReasonAsync(sweep.Run<SubD>(ModelGrid.Model, [profile]), RhinoReason.Unsupported);
    }
}

public sealed class PipeTests {
    [Fact]
    public Task AFlatCappedTaperedPipeEnclosesTheOuterFrustumMinusItsBoreOnAnyRailDomain()
        => Gen.Int[15, 45].Select(Gen.Int[3, 6], Gen.Int[7, 10], Gen.Bool, Gen.Int[-20, 20]).SampleAsync(
            static async (length, start, end, hollow, origin) => {
                using LineCurve rail = new(Point3d.Origin, new Point3d(0, 0, length)) { Domain = new Interval(origin, origin + 9) };
                Pipe pipe = new((start, end)) {
                    Inner = hollow ? Some<Law>((1d, 2d)) : None,
                    Cap = PipeCapMode.Flat,
                };
                using Brep result = await RhinoHost.RunAsync(pipe.Single(ModelGrid.Model, rail));
                double volume = double.Pi * length / 3d * (start * start + start * end + end * end - (hollow ? 7d : 0d));
                Assert.True(result.IsSolid);
                Assert.Equal(volume, result.GetVolume(), result.GetArea() * ModelGrid.Model.Absolute);
                double middle = (start + end) / 2d;
                Assert.False(result.IsPointInside(new Point3d(middle, 0, 1), ModelGrid.Model.Absolute, strictlyIn: true));
                Assert.True(result.IsPointInside(new Point3d(middle, 0, length - 1), ModelGrid.Model.Absolute, strictlyIn: true));
            }, iter: 20);

    [Fact]
    public async Task AThicknessThatVanishesOnlyAtTheMiddleStationRefusesTheEntirePipe() {
        using LineCurve rail = new(Point3d.Origin, new Point3d(0, 0, 12)) { Domain = new Interval(7, 19) };
        Func<double, double> bore = static t => 3d - 4d * double.Abs(t - 0.5d);
        Pipe pipe = new(3d) { Inner = Some<Law>(bore), Spacing = new Spacing.Count(3) };
        Fault<RhinoReason> failure = await Expect.FailReasonAsync(pipe.Run(ModelGrid.Model, rail), RhinoReason.OutOfRange);
        Assert.Equal(Some(1), failure.Index);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task APipeWithoutRadiusStationsIsMissingItsSection(bool hollow) {
        using LineCurve rail = new(Point3d.Origin, new Point3d(0, 0, 12));
        Pipe pipe = new(3d) { Spacing = new Spacing.Stations(CurveMeasure.Parameter, []), Inner = hollow ? Some<Law>(1d) : None };
        _ = await Expect.FailReasonAsync(pipe.Run(ModelGrid.Model, rail), RhinoReason.Missing);
    }
}
