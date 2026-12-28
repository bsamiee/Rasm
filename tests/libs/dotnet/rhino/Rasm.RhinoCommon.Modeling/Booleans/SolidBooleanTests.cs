using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Analysis;
using Rasm.RhinoCommon.Modeling.Booleans;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Booleans;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class SolidBooleanTests {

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
                return Assert.IsType<Brep>(planar ? patch.ToBrep() : new Box(placement, span, depth, new Interval(0d, 2d)).ToBrep());
            }).Strict());
            using Shapes<Brep> regions = await RhinoHost.RunAsync(
                new SolidBoolean(SetOperation.Union) { Planar = planar ? Some(placement) : None }
                    .Run(ModelGrid.Model, new Operands<Brep>(operands.Values.Take(count), operands.Values.Skip(count))));
            Assert.Equal(2, regions.Values.Count);
            Assert.Equal(2, regions.Sources.Count);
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
        using Brep narrow = lower.ToBrep();
        Assert.NotNull(narrow);
        using Brep wide = upper.ToBrep();
        Assert.NotNull(wide);
        using Shapes<Brep> regions = await RhinoHost.RunAsync(new SolidBoolean(SetOperation.Union) { Planar = plane }
            .Run(ModelGrid.Model, new Operands<Brep>([narrow, wide])));
        Assert.Equal([Seq(0), Seq(1)], regions.Values.Index().OrderBy(static pair => pair.Item.GetArea()).Select(pair => regions.Sources[pair.Index]));
    }

    [Fact]
    public Task ARefusedUnionLocatesBothEndsOfTheIntersectionOnTheNakedEdges()
        => ModelGrid.Point.Select(Gen.Int[2, 12]).SampleAsync(static async (origin, size) => {
            using Brep block = new Box(new BoundingBox(origin, origin + new Vector3d(size, size, size))).ToBrep();
            Assert.NotNull(block);
            Point3d first = origin + new Vector3d(size / 2d, size / 4d, size);
            Point3d last = first + size / 2d * Vector3d.YAxis;
            Vector3d rise = size / 2d * Vector3d.ZAxis;
            using Brep sheet = Brep.CreateFromCornerPoints(first - rise, last - rise, last + rise, first + rise, ModelGrid.Model.Absolute);
            Fin<Shapes<Brep>> result = await RhinoHost.RunSafeAsync(new SolidBoolean(SetOperation.Union).Run(ModelGrid.Model, new Operands<Brep>([block, sheet])));
            Fault<RhinoReason> refusal = Expect.FailedReason(result, RhinoReason.Declined);
            Finding.Located location = Assert.IsType<Finding.Located>(Assert.Single(refusal.Findings));
            Assert.Equal(DefectKind.NakedEdges, location.Kind);
            Assert.Collection(location.At.OrderBy(static point => point.Y),
                point => RhinoHost.PointsClose(first, point, ModelGrid.Model.Absolute),
                point => RhinoHost.PointsClose(last, point, ModelGrid.Model.Absolute));
        }, iter: 12);

    [Fact]
    public async Task PlanarBooleansCannotSilentlyIgnoreNonManifoldMode() {
        using PlaneSurface surface = new(Plane.WorldXY, new Interval(0, 4), new Interval(0, 2));
        using Brep sheet = surface.ToBrep();
        Assert.NotNull(sheet);
        SolidBoolean union = new(SetOperation.Union) { Planar = Some(Plane.WorldXY), ManifoldOnly = false };
        _ = await Expect.FailReasonAsync(union.Run(ModelGrid.Model, new Operands<Brep>([sheet])), RhinoReason.Unsupported);
    }

    // --- [PARTITIONS]

    [Fact]
    public async Task CuttingAwayAnEntireWorkpieceLeavesTheOtherPiecesWithTheirOriginalOwner() {
        using Brep erased = new Box(new BoundingBox(1, 6, 1, 2, 7, 2)).ToBrep();
        Assert.NotNull(erased);
        using Brep wall = new Box(new BoundingBox(-5, -1, 0, 8, 4, 3)).ToBrep();
        Assert.NotNull(wall);
        using Brep cutter = new Box(new BoundingBox(0, -2, -1, 3, 8, 4)).ToBrep();
        Assert.NotNull(cutter);
        using Shapes<Brep> result = await RhinoHost.RunAsync(new SolidBoolean(SetOperation.Difference)
            .Run(ModelGrid.Model, new Operands<Brep>([erased, wall], Seq(cutter))));
        Assert.Equal(Seq(Seq(1), Seq(1)), result.Sources);
        Assert.Equal(Seq(0), Assert.Single(result.Findings.OfType<Finding.Unused>()).Inputs);
        Assert.Equal(2, result.Values.Count);
        Assert.All(result.Values.OrderBy(static piece => piece.GetBoundingBox(accurate: true).Min.X), static (piece, at) => {
            using VolumeMassProperties? mass = VolumeMassProperties.Compute(piece);
            Assert.NotNull(mass);
            Assert.Equal(75d, mass.Volume, ModelGrid.Model.Absolute);
            RhinoHost.PointsClose(new Point3d(at is 0 ? -2.5d : 5.5d, 1.5d, 1.5d), mass.Centroid, ModelGrid.Model.Absolute);
        });
    }

    [Fact]
    public Task APlanarSplitCountsOverlappingCuttersOnlyOnce()
        => Gen.Int[1, 5].Select(Gen.Int[1, 5], Gen.Int[2, 8]).SampleAsync(static async (side, overlap, height) => {
            int width = 4 * side + overlap;
            using PlaneSurface face = new(Plane.WorldYZ, new Interval(0, width), new Interval(0, height));
            using PlaneSurface left = new(Plane.WorldYZ, new Interval(side, 2 * side + overlap), new Interval(-1, height + 1));
            using PlaneSurface right = new(Plane.WorldYZ, new Interval(2 * side, width - side), new Interval(-1, height + 1));
            using Brep source = face.ToBrep();
            Assert.NotNull(source);
            using Brep one = left.ToBrep();
            Assert.NotNull(one);
            using Brep two = right.ToBrep();
            Assert.NotNull(two);
            using Shapes<Brep> split = await RhinoHost.RunAsync(new SolidBoolean(SetOperation.Split) { Planar = Plane.WorldYZ }
                .Run(ModelGrid.Model, new Operands<Brep>([source], Seq(one, two))));
            Assert.Equal(Seq(Seq(0), Seq(0), Seq(0)), split.Sources);
            Assert.Equal(3, split.Values.Count);
            Assert.All(split.Values.Take(2).OrderBy(static part => part.GetBoundingBox(accurate: true).Min.Y), (part, index) => {
                using AreaMassProperties? region = AreaMassProperties.Compute(part);
                Assert.NotNull(region);
                Assert.Equal((double)side * height, region.Area, ModelGrid.Model.Absolute);
                RhinoHost.PointsClose(new Point3d(0, index is 0 ? side / 2d : width - side / 2d, height / 2d), region.Centroid, ModelGrid.Model.Absolute);
            });
            Assert.Equal((width - 2d * side) * height, split.Values[2].GetArea(), ModelGrid.Model.Absolute);
        }, iter: 12);
}
