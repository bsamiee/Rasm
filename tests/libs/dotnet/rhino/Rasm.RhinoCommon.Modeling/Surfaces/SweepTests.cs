using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Curves;
using Rasm.RhinoCommon.Modeling.Placement;
using Rasm.RhinoCommon.Modeling.Surfaces;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Surfaces;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class SweepTests {

    // --- [SHAPES]

    [Fact]
    public Task AnObliqueTwoSidedSweepDoublesNormalHeightAndKeepsTheProfileCentered()
        => ModelGrid.Size.Select(ModelGrid.Size, ModelGrid.Size, ModelGrid.Size).SampleAsync(static async (width, depth, run, rise) => {
            using PolylineCurve profile = new(new Rectangle3d(Plane.WorldXY, width, depth).ToPolyline());
            using Brep prism = await RhinoHost.RunAsync(new Sweep.Straight(new Vector3d(run, 0, rise)) { BothSides = true, Cap = true }.Single(ModelGrid.Model, [profile]));
            Assert.True(prism.IsSolid);
            Assert.Equal(width * depth * 2d * rise, prism.GetVolume(), prism.GetArea() * ModelGrid.Model.Absolute);
            RhinoHost.PointsClose(new Point3d(width / 2d, depth / 2d, 0), prism.GetBoundingBox(accurate: true).Center, ModelGrid.Model.Absolute);
        }, iter: 16);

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

    // --- [REFUSALS]

    [Fact]
    public async Task ASweepRefusesAnOptionItWouldOtherwiseDrop() {
        using ArcCurve circle = new(new Circle(4d));
        using LineCurve left = new(Point3d.Origin, new Point3d(0, 0, 8));
        using LineCurve right = new(new Point3d(4, 0, 0), new Point3d(4, 0, 8));
        using LineCurve lower = new(left.PointAtStart, right.PointAtStart);
        using LineCurve upper = new(left.PointAtEnd, right.PointAtEnd);
        Line axis = new(Point3d.Origin, new Point3d(0, 0, 3));
        Sweep.OnRails parts = new(left, right) { InParts = true };
        Seq<SurfaceSection> drawn = [lower, upper];
        using Shapes<Brep> strip = await RhinoHost.RunAsync(parts.Run(ModelGrid.Model, drawn));
        Assert.Equal(32d, strip.Values.AsEnumerable().Sum(static part => part.GetArea()), 24d * ModelGrid.Model.Absolute);
        await Assert.AllAsync<(Sweep Request, Seq<SurfaceSection> Sections)>([
            (parts, [(lower, left.Domain.T0, right.Domain.T0), (upper, left.Domain.T1, right.Domain.T1)]),
            (parts, [Point3d.Origin, lower, upper]),
            (parts with { MaintainHeight = true }, drawn),
            (parts with { AutoAdjust = false }, drawn),
            (parts with { Fit = new CurveRebuild.Points(6) }, drawn),
            (parts with { Slashes = [new Point2d(0.25d, 0.5d)] }, drawn),
            (parts with { PreserveLastShape = true }, drawn),
            (new Sweep.OnRail(new Rail.Frenet(left)), [lower]),
            (new Sweep.Straight(4d * Vector3d.ZAxis) { BothSides = true, Taper = Some(new Taper(0.1d)) }, [circle]),
            (new Sweep.Revolved(axis) { Rail = Some<Curve>(circle), Angles = new Interval(0, double.Pi) }, [lower]),
            (new Sweep.Revolved(axis) { ScaleHeight = true }, [lower]),
        ], static async row => {
            _ = await Expect.FailReasonAsync(row.Request.Run(ModelGrid.Model, row.Sections), RhinoReason.Unsupported);
        });
    }

    [Fact]
    public async Task ARoadlikeFrameDoesNotTakeWorldUpForAMissingDirection() {
        using LineCurve path = new(Point3d.Origin, new Point3d(8, 0, 0));
        using LineCurve profile = new(Point3d.Origin, new Point3d(0, 2, 0));
        _ = await Expect.FailReasonAsync(new Sweep.OnRail(new Rail.Roadlike(path, Vector3d.Zero)).Run(ModelGrid.Model, [profile]), RhinoReason.Invalid);
    }

    [Fact]
    public async Task AProfileIsNamedWhenItsPlaceIsOffTheRailOrMissing() {
        using LineCurve rail = new(new Line(Point3d.Origin, new Point3d(0, 0, 8)), 10d, 18d);
        using LineCurve upper = new(new Point3d(-3, 0, 6), new Point3d(3, 0, 6));
        using LineCurve lower = new(new Point3d(-2, 0, 2), new Point3d(2, 0, 2));
        Sweep.OnRail sweep = new(rail);
        Fault<RhinoReason> off = await Expect.FailReasonAsync(sweep.Run(ModelGrid.Model, [Point3d.Origin, (upper, 16d), (lower, 0.25d)]), RhinoReason.OutOfRange);
        Fault<RhinoReason> missing = await Expect.FailReasonAsync(sweep.Run(ModelGrid.Model, [(upper, 16d), lower]), RhinoReason.Mismatched);
        Assert.Equal((Some(2), Some(1)), (off.Index, missing.Index));
    }
}

public sealed class PipeTests {
    [Fact]
    public Task AFlatCappedTaperedPipeEnclosesTheOuterFrustumMinusItsBoreOnAnyRailDomain()
        => Gen.Int[15, 45].Select(Gen.Int[3, 6], Gen.Int[7, 10], Gen.Bool, Gen.Int[-20, 20]).SampleAsync(
            static async (length, start, end, hollow, origin) => {
                using LineCurve rail = new(Point3d.Origin, new Point3d(0, 0, length)) { Domain = new Interval(origin, origin + 9) };
                Pipe pipe = new((start, end)) { Inner = hollow ? Some<Law>((1d, 2d)) : None, Cap = PipeCapMode.Flat };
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
        Law bore = new(static t => 3d - 4d * double.Abs(t - 0.5d));
        Pipe pipe = new(3d) { Inner = Some(bore), Spacing = new Spacing.Count(3) };
        Assert.Equal(Some(1), (await Expect.FailReasonAsync(pipe.Run(ModelGrid.Model, rail), RhinoReason.OutOfRange)).Index);
    }
}
