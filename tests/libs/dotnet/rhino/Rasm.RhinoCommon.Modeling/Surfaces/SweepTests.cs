using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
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
            Sweep.Straight sweep = new(new Vector3d(run, 0, rise)) { BothSides = true, Cap = true };
            using Brep prism = await RhinoHost.RunAsync(sweep.Single(ModelGrid.Model, [profile]));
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
        Sweep.Straight sweep = new(4d * Vector3d.ZAxis) { BothSides = true, Taper = Some<Taper>(new Taper.FromBase(0.1d)) };
        _ = await Expect.FailReasonAsync(sweep.Run(ModelGrid.Model, [profile]), RhinoReason.Unsupported);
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
        Rail rail = new(path) { Alignment = new Alignment.Roadlike(new Vector3d(0, 0, z)) };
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
        Sweep.OnRails sweep = new(first, edge) { SecondContinuity = BlendContinuity.Tangency };
        Fault<RhinoReason> failure = await Expect.FailReasonAsync(sweep.Run(ModelGrid.Model, [lower]), RhinoReason.Mismatched);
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
        Law.Function scale = new(_ => {
            sampled.Swap(static _ => Some(RhinoApp.IsOnMainThread));
            return double.NaN;
        });
        ProfilePlacing.Driven placing = new(Plane.WorldXY, new Spacing.Count(2)) { Placement = new LawPlacement { Scale = scale } };
        Fin<Shapes<Brep>> result = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from id in IO.lift(() => doc.Objects.AddBrep(box))
            let brep = Assert.IsType<Brep>(doc.Objects.FindGeometry(id))
            let sweep = new Sweep.OnRail(new Rail(brep.Edges[0])) { Placing = placing }
            from started in Session.Detached(sweep.Run(ModelGrid.Model, [profile]))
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
        Sweep.OnRail sweep = new(new Rail(path)) { Placing = new ProfilePlacing.At([16d, 0.25d]) };
        Fault<RhinoReason> fault = await Expect.FailReasonAsync(sweep.Run(ModelGrid.Model, [upper, lower]), RhinoReason.OutOfRange);
        Assert.Equal(Some(1), fault.Index);
    }

    [Fact]
    public async Task ASecondProfileCannotBorrowTheFirstProfilesPairOfRailParameters() {
        using LineCurve left = new(Point3d.Origin, new Point3d(0, 0, 8));
        using LineCurve right = new(new Point3d(4, 0, 0), new Point3d(4, 0, 8));
        using LineCurve lower = new(left.PointAtStart, right.PointAtStart);
        using LineCurve upper = new(left.PointAtEnd, right.PointAtEnd);
        Sweep.OnRails sweep = new(left, right) { Placing = new ProfilePlacing.OnBoth([(left.Domain.T0, right.Domain.T0)]) };
        _ = await Expect.FailReasonAsync(sweep.Run(ModelGrid.Model, [lower, upper]), RhinoReason.Mismatched);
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
            Sweep.OnRails sweep = new(left, right) { Placing = new ProfilePlacing.OnBoth(pairs) };
            Fault<RhinoReason> fault = await Expect.FailReasonAsync(sweep.Run(ModelGrid.Model, pairs.Map<Curve>(_ => section)), RhinoReason.OutOfRange);
            Assert.Equal(Some(bad), fault.Index);
        }, iter: 32);

    [Fact]
    public async Task AnEmptyListOfExplicitStationsCannotStandInForAProfile() {
        using LineCurve path = new(Point3d.Origin, new Point3d(0, 0, 8));
        _ = await Expect.FailReasonAsync(new ProfilePlacing.At([]).WithProfiles(ModelGrid.Model, new Rail(path), [], static (profiles, _) => IO.pure(profiles.Count)), RhinoReason.Mismatched);
    }

    [Fact]
    public async Task ADrivingPatternThatPlacesNoSectionsRefusesTheSweep() {
        using LineCurve path = new(Point3d.Origin, new Point3d(0, 0, 8));
        using ArcCurve section = new(new Circle(2d));
        Sweep.OnRail sweep = new(new Rail(path)) { Placing = new ProfilePlacing.Driven(Plane.WorldXY, new Spacing.Parameters([])) };
        _ = await Expect.FailReasonAsync(sweep.Run(ModelGrid.Model, [section]), RhinoReason.Missing);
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
        ProfilePlacing pairs = new ProfilePlacing.OnBoth([(left.Domain.T0, right.Domain.T0), (left.Domain.T1, right.Domain.T1)]);
        await Assert.AllAsync([
            sweep with { Placing = pairs },
            sweep with { MaintainHeight = true },
            sweep with { AutoAdjust = false },
            sweep with { Fit = new CurveRebuild.Points(6) },
            sweep with { Start = Point3d.Origin },
            sweep with { End = right.PointAtEnd },
            sweep with { Slashes = [new Point2d(0.25d, 0.5d)] },
            sweep with { PreserveLastShape = true },
        ], async request => {
            _ = await Expect.FailReasonAsync(request.Run(ModelGrid.Model, [lower, upper]), RhinoReason.Unsupported);
        });
    }
}

public sealed class PipeTests {
    [Fact]
    public Task AFlatCappedTaperedPipeEnclosesTheOuterFrustumMinusItsBoreOnAnyRailDomain()
        => Gen.Int[15, 45].Select(Gen.Int[3, 6], Gen.Int[7, 10], Gen.Bool, Gen.Int[-20, 20]).SampleAsync(
            static async (length, start, end, hollow, origin) => {
                using LineCurve rail = new(Point3d.Origin, new Point3d(0, 0, length)) { Domain = new Interval(origin, origin + 9) };
                Pipe pipe = new(new Law.Linear(start, end)) {
                    Inner = hollow ? Some<Law>(new Law.Linear(1d, 2d)) : None,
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
        Pipe pipe = new(new Law.Constant(3d)) { Inner = Some<Law>(Law.Even([1d, 3d, 1d]).ThrowIfFail()), Spacing = new Spacing.Count(3) };
        Fault<RhinoReason> failure = await Expect.FailReasonAsync(pipe.Run(ModelGrid.Model, rail), RhinoReason.OutOfRange);
        Assert.Equal(Some(1), failure.Index);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task APipeWithoutRadiusStationsIsMissingItsSection(bool hollow) {
        using LineCurve rail = new(Point3d.Origin, new Point3d(0, 0, 12));
        Pipe pipe = new(new Law.Constant(3d)) { Spacing = new Spacing.Parameters([]), Inner = hollow ? Some<Law>(new Law.Constant(1d)) : None };
        _ = await Expect.FailReasonAsync(pipe.Run(ModelGrid.Model, rail), RhinoReason.Missing);
    }
}
