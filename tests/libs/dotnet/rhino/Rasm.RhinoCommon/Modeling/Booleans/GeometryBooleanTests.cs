using CsCheck;
using Rasm.RhinoCommon.Modeling;
using Rasm.RhinoCommon.Modeling.Analysis;
using Rasm.RhinoCommon.Modeling.Booleans;
using Rasm.RhinoCommon.Modeling.Meshes;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Modeling.Booleans;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class GeometryBooleanTests {

    // --- [UNIONS]

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public Task EachUnionedRegionNamesExactlyTheOperandsItCovers(bool planar)
        => ModelGrid.Frame.Select(Gen.Int[2, 4]).SampleAsync(async (placement, count) => {
            Seq<Interval> spans = toSeq(Enumerable.Range(0, 2 * count))
                .Map(static index => index % 2 * 100 + index / 2 * 3)
                .Map(static start => new Interval(start, start + 4))
                .Strict();
            Interval depth = new(0d, 5d);
            using Shapes<Brep> operands = new(spans.Map(span => {
                using PlaneSurface patch = new(placement, span, depth);
                return planar ? patch.ToBrep() : new Box(placement, span, depth, new Interval(0d, 2d)).ToBrep();
            }).Strict());
            using Shapes<Brep> regions = await RhinoHost.RunAsync(
                new GeometryBoolean(SetOperation.Union) { Planar = planar ? Some(placement) : None }
                    .Run<Brep>(ModelGrid.Model, new Operands([.. operands.Values.Take(count)], [.. operands.Values.Skip(count)])));
            Assert.Equal(2, regions.Values.Count);
            Assert.All(regions.Values.Map(static (brep, index) => (Brep: brep, Index: index, brep.GetBoundingBox(accurate: true).Center))
                .OrderBy(row => (row.Center - placement.Origin) * placement.XAxis), (row, side) => {
                    double length = 3d * count + 1d;
                    Point3d center = placement.PointAt(100d * side + length / 2d, depth.Mid, planar ? 0d : 1d);
                    RhinoHost.PointsClose(center, row.Center, ModelGrid.Model.Absolute);
                    Assert.Equal(length * depth.Length * (planar ? 1d : 2d), planar ? row.Brep.GetArea() : row.Brep.GetVolume(), ModelGrid.Model.Absolute);
                    Assert.Equal(Enumerable.Range(0, count).Select(step => 2 * step + side), regions.Sources[row.Index].Order());
                });
        }, iter: 10);

    [Fact]
    public async Task ParallelStripsWithOverlappingBoundsKeepSeparateOwners() {
        Plane plane = new(Point3d.Origin, new Vector3d(1, 1, 0), new Vector3d(-1, 1, 0));
        using PlaneSurface lower = new(plane, new Interval(-10, 10), new Interval(0, 1));
        using PlaneSurface upper = new(plane, new Interval(-10, 10), new Interval(2, 4));
        using Brep narrow = Assert.IsType<Brep>(lower.ToBrep());
        using Brep wide = Assert.IsType<Brep>(upper.ToBrep());
        using Shapes<Brep> regions = await RhinoHost.RunAsync(new GeometryBoolean(SetOperation.Union) { Planar = plane }
            .Run<Brep>(ModelGrid.Model, new Operands([narrow, wide])));
        Assert.Equal([Seq(0), Seq(1)], regions.Values.Index().OrderBy(static pair => pair.Item.GetArea()).Select(pair => regions.Sources[pair.Index]));
    }

    [Fact]
    public Task ARefusedUnionLocatesBothEndsOfTheIntersectionOnTheNakedEdges()
        => ModelGrid.Point.Select(Gen.Int[2, 12]).SampleAsync(static async (origin, size) => {
            using Brep block = Assert.IsType<Brep>(new BoundingBox(origin, origin + new Vector3d(size, size, size)).ToBrep());
            Point3d first = origin + new Vector3d(size / 2d, size / 4d, size);
            Point3d last = first + size / 2d * Vector3d.YAxis;
            Vector3d rise = size / 2d * Vector3d.ZAxis;
            using Brep sheet = Brep.CreateFromCornerPoints(first - rise, last - rise, last + rise, first + rise, ModelGrid.Model.Absolute);
            Assert.NotNull(sheet);
            Fault<RhinoReason> refusal = await Expect.FailReasonAsync(
                new GeometryBoolean(SetOperation.Union).Run<Brep>(ModelGrid.Model, new Operands([block, sheet])), RhinoReason.Declined);
            Finding.Located location = Assert.IsType<Finding.Located>(Assert.Single(refusal.Findings));
            Assert.Equal(DefectKind.NakedEdges, location.Kind);
            Assert.Collection(location.At.OrderBy(static point => point.Y),
                point => RhinoHost.PointsClose(first, point, ModelGrid.Model.Absolute),
                point => RhinoHost.PointsClose(last, point, ModelGrid.Model.Absolute));
        }, iter: 12);

    [Fact]
    public async Task PlanarBooleansCannotSilentlyIgnoreNonManifoldMode() {
        using PlaneSurface surface = new(Plane.WorldXY, new Interval(0, 4), new Interval(0, 2));
        using Brep sheet = Assert.IsType<Brep>(surface.ToBrep());
        GeometryBoolean union = new(SetOperation.Union) { Planar = Some(Plane.WorldXY), ManifoldOnly = false };
        _ = await Expect.FailReasonAsync(union.Run<Brep>(ModelGrid.Model, new Operands([sheet])), RhinoReason.Unsupported);
    }

    // --- [PARTITIONS]

    [Fact]
    public async Task CuttingAwayAnEntireWorkpieceLeavesTheOtherPiecesWithTheirOriginalOwner() {
        using Brep erased = Assert.IsType<Brep>(new BoundingBox(1, 6, 1, 2, 7, 2).ToBrep());
        using Brep wall = Assert.IsType<Brep>(new BoundingBox(-5, -1, 0, 8, 4, 3).ToBrep());
        using Brep cutter = Assert.IsType<Brep>(new BoundingBox(0, -2, -1, 3, 8, 4).ToBrep());
        using BooleanShapes<Brep> result = await RhinoHost.RunAsync(new GeometryBoolean(SetOperation.Difference)
            .Run<Brep>(ModelGrid.Model, new Operands([erased, wall], [cutter])));
        Assert.Equal(Seq(Seq(1), Seq(1)), result.Sources);
        Assert.Equal(Seq(Seq(0), Seq(0)), result.Pieces.Map(static piece => piece.Cutters));
        Assert.Equal(Seq(0), Assert.Single(result.Findings.OfType<Finding.Unused>()).Inputs);
        Assert.All(result.Values.OrderBy(static piece => piece.GetBoundingBox(accurate: true).Min.X), static (piece, at) => {
            Assert.Equal(75d, piece.GetVolume(), ModelGrid.Model.Absolute);
            RhinoHost.PointsClose(new Point3d(at is 0 ? -2.5d : 5.5d, 1.5d, 1.5d), piece.GetBoundingBox(accurate: true).Center, ModelGrid.Model.Absolute);
        });
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task ACutThatOnlyClosesAtALooserToleranceIsRefusedUnlessThatToleranceWasGiven(bool allowed) {
        double looser = 4d * ModelGrid.Model.Absolute;
        using Brep block = Assert.IsType<Brep>(new BoundingBox(0, 0, 0, 8, 6, 4).ToBrep());
        using Brep sheet = Brep.CreateFromCornerPoints(
            new Point3d(3, looser / 2d, -1), new Point3d(3, 7, -1), new Point3d(3, 7, 5), new Point3d(3, looser / 2d, 5), ModelGrid.Model.Absolute);
        Assert.NotNull(sheet);
        GeometryBoolean difference = new(SetOperation.Difference) { LooserTolerance = Conversions.Present(allowed, looser) };
        using BooleanShapes<Brep> cut = await RhinoHost.RunAsync(difference.Attempt<Brep>(ModelGrid.Model, new Operands([block], [sheet])));
        Assert.Equal(allowed ? Seq<int>() : Seq(0), cut.Refused.Bind(static row => row.At));
        Assert.Equal(allowed ? Seq((looser, Seq(0))) : Seq<(double, Seq<int>)>(), toSeq(cut.Findings.OfType<Finding.ToleranceRaised>()).Map(static raised => (raised.Tolerance, raised.Inputs)));
    }

    [Fact]
    public async Task ACutOrAnUpdateThatLosesAStoneFailsUnlessAPartialAnswerIsAskedFor() {
        using Brep left = Assert.IsType<Brep>(new BoundingBox(0, 0, 0, 4, 2, 2).ToBrep());
        using Brep right = Assert.IsType<Brep>(new BoundingBox(20, 0, 0, 24, 2, 2).ToBrep());
        using Brep broken = right.DuplicateBrep();
        _ = broken.Faces.Add(0);
        using Brep joint = Assert.IsType<Brep>(new BoundingBox(-1, -1, 1, 25, 3, 3).ToBrep());
        GeometryBoolean difference = new(SetOperation.Difference);
        using BooleanShapes<Brep> cut = await RhinoHost.RunAsync(difference.Run<Brep>(ModelGrid.Model, new Operands([left, right], [joint])));
        Brep standing = Assert.Single(cut.From(0));
        Operands changed = new([left, broken], [joint]);
        await Assert.AllAsync([difference.Run<Brep>(ModelGrid.Model, changed), cut.Updated(ModelGrid.Model, changed)],
            static async lost => Assert.Equal(Some(1), (await Expect.FailReasonAsync(lost, RhinoReason.Invalid)).Index));
        Assert.All(cut.Values, static piece => Assert.False(piece.Disposed));
        using BooleanShapes<Brep> rest = await RhinoHost.RunAsync(cut.AttemptUpdated(ModelGrid.Model, changed));
        Assert.Same(standing, Assert.Single(rest.Values));
        Assert.Equal(Seq(1), Assert.Single(rest.Refused).At);
    }

    [Fact]
    public Task APlanarSplitCountsOverlappingCuttersOnlyOnce()
        => Gen.Int[1, 5].Select(Gen.Int[1, 5], Gen.Int[2, 8]).SampleAsync(static async (side, overlap, height) => {
            int width = 4 * side + overlap;
            using PlaneSurface face = new(Plane.WorldYZ, new Interval(0, width), new Interval(0, height));
            using PlaneSurface left = new(Plane.WorldYZ, new Interval(side, 2 * side + overlap), new Interval(-1, height + 1));
            using PlaneSurface right = new(Plane.WorldYZ, new Interval(2 * side, width - side), new Interval(-1, height + 1));
            using Brep source = Assert.IsType<Brep>(face.ToBrep());
            using Brep one = Assert.IsType<Brep>(left.ToBrep());
            using Brep two = Assert.IsType<Brep>(right.ToBrep());
            using Shapes<Brep> split = await RhinoHost.RunAsync(new GeometryBoolean(SetOperation.Split) { Planar = Plane.WorldYZ }
                .Run<Brep>(ModelGrid.Model, new Operands([source], [one, two])));
            Assert.Equal(Seq(Seq(0), Seq(0), Seq(0)), split.Sources);
            Assert.All(split.Values.Take(2).OrderBy(static part => part.GetBoundingBox(accurate: true).Min.Y), (part, index) => {
                Assert.Equal((double)side * height, part.GetArea(), ModelGrid.Model.Absolute);
                RhinoHost.PointsClose(new Point3d(0, index is 0 ? side / 2d : width - side / 2d, height / 2d), part.GetBoundingBox(accurate: true).Center, ModelGrid.Model.Absolute);
            });
            Assert.Equal((width - 2d * side) * height, split.Values[2].GetArea(), ModelGrid.Model.Absolute);
        }, iter: 12);

    // --- [MESHES]

    [Theory]
    [InlineData(HostSetting.Enabled, HostSetting.Kept, false)]
    [InlineData(HostSetting.Kept, HostSetting.Disabled, false)]
    [InlineData(HostSetting.Disabled, HostSetting.Kept, true)]
    [InlineData(HostSetting.Kept, HostSetting.Enabled, true)]
    public async Task BooleansRefuseOverridesThatRequireTheSplitKernel(HostSetting coplanar, HostSetting ngons, bool split) {
        using Mesh solid = Mesh.CreateFromBox(new BoundingBox(0, 0, 0, 4, 3, 2), 1, 1, 1);
        Assert.NotNull(solid);
        using Mesh cutter = Mesh.CreateFromBox(new BoundingBox(1, -1, -1, 3, 4, 3), 1, 1, 1);
        Assert.NotNull(cutter);
        GeometryBoolean operation = new(split ? SetOperation.Split : SetOperation.Union) {
            Cutting = new MeshCutting { SplitAtCoplanar = coplanar, CreateNgons = ngons },
            ResolveSelfIntersections = split,
        };
        _ = await Expect.FailReasonAsync(operation.Run<Mesh>(ModelGrid.Model, new Operands([solid], [cutter])), RhinoReason.Unsupported);
    }

    [Fact]
    public async Task AWallWithNothingToCutComesBackAsACopy() {
        using Mesh wall = Mesh.CreateFromBox(new BoundingBox(0, 0, 0, 4, 3, 2), 1, 1, 1);
        Assert.NotNull(wall);
        using Shapes<Mesh> made = await RhinoHost.RunAsync(new GeometryBoolean(SetOperation.Difference).Run<Mesh>(ModelGrid.Model, new Operands([wall], [])));
        Mesh copy = Assert.Single(made.Values);
        Assert.NotSame(wall, copy);
        Assert.Equal(24d, Math.Abs(copy.Volume()), ModelGrid.Model.Absolute);
        Assert.Equal(Seq(0), Assert.Single(made.Sources));
    }
}
