using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Analysis;
using Rasm.RhinoCommon.Modeling.Booleans;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Booleans;

public sealed class SolidBooleanTests {
    [Fact]
    public Task DifferenceOfACornerOverlapIsOneValidSolidWithTheOverlapRemoved()
        => s_corner.SampleAsync(static async corner => {
            using Brep kept = new Box(new BoundingBox(Point3d.Origin, corner.Extent)).ToBrep();
            using Brep cutter = new Box(new BoundingBox(corner.Cut, corner.Cut + new Vector3d(corner.Extent))).ToBrep();
            using Shapes<Brep> solid = await RhinoHost.RunAsync(new SolidBoolean(SetOperation.Difference).Run(ModelGrid.Model, new Operands<Brep>([kept], [cutter])));
            Brep piece = Assert.Single(solid.Values);
            using VolumeMassProperties? mass = VolumeMassProperties.Compute(piece);
            BoundingBox bounds = piece.GetBoundingBox(accurate: true);
            Assert.True(piece.IsValidTopology(out string topology), topology);
            Assert.True(piece.IsValidGeometry(out string geometry), geometry);
            Assert.True(piece.IsSolid);
            Assert.Equal(
                corner.Extent.X * corner.Extent.Y * corner.Extent.Z - (corner.Extent.X - corner.Cut.X) * (corner.Extent.Y - corner.Cut.Y) * (corner.Extent.Z - corner.Cut.Z),
                Assert.IsType<VolumeMassProperties>(mass).Volume,
                piece.GetArea() * ModelGrid.Model.Absolute);
            Assert.InRange(bounds.Min.DistanceTo(Point3d.Origin) + bounds.Max.DistanceTo(corner.Extent), 0d, ModelGrid.Model.Absolute);
        });

    [Fact]
    public Task ARefusedUnionLocatesBothEndsOfTheIntersectionOnTheNakedEdges()
        => ModelGrid.Point.Select(Gen.Int[2, 12]).SampleAsync(static async (origin, size) => {
            using Brep block = new Box(new BoundingBox(origin, origin + new Vector3d(size, size, size))).ToBrep();
            Point3d first = origin + new Vector3d(size / 2d, size / 4d, size);
            Point3d last = first + size / 2d * Vector3d.YAxis;
            Vector3d rise = size / 2d * Vector3d.ZAxis;
            using Brep sheet = Brep.CreateFromCornerPoints(first - rise, last - rise, last + rise, first + rise, ModelGrid.Model.Absolute);
            Fin<Shapes<Brep>> result = await RhinoHost.RunSafeAsync(new SolidBoolean(SetOperation.Union).Run(ModelGrid.Model, new Operands<Brep>([block, sheet])));
            Fault<RhinoReason> refusal = Expect.FailedReason(result, RhinoReason.Declined);
            Finding.Located location = Assert.IsType<Finding.Located>(Assert.Single(refusal.Findings));
            Assert.Equal(DefectKind.NakedEdges, location.Kind);
            Assert.Collection(location.At.OrderBy(static point => point.Y),
                point => Assert.InRange(point.DistanceTo(first), 0d, ModelGrid.Model.Absolute),
                point => Assert.InRange(point.DistanceTo(last), 0d, ModelGrid.Model.Absolute));
        }, iter: 12);

    [Fact]
    public async Task CuttingAwayAnEntireWorkpieceLeavesTheOtherPiecesWithTheirOriginalOwner() {
        using Brep erased = new Box(new BoundingBox(1, 1, 1, 2, 2, 2)).ToBrep();
        using Brep wall = new Box(new BoundingBox(-5, -1, 0, 8, 4, 3)).ToBrep();
        using Brep cutter = new Box(new BoundingBox(0, -2, -1, 3, 5, 4)).ToBrep();
        using Shapes<Brep> result = await RhinoHost.RunAsync(new SolidBoolean(SetOperation.Difference)
            .Run(ModelGrid.Model, new Operands<Brep>([erased, wall], [cutter])));
        Assert.Equal(Seq(Seq(1), Seq(1)), result.Sources);
        Assert.Equal(Seq(0), Assert.Single(result.Findings.OfType<Finding.Unused>()).Inputs);
        Assert.Equal(2d * 5d * 5d * 3d, result.Values.Sum(static piece => piece.GetVolume()), wall.GetArea() * ModelGrid.Model.Absolute);
        Assert.All(result.Values, static piece => Assert.True(piece.IsSolid));
    }

    [Fact]
    public Task APlanarSplitCountsOverlappingCuttersOnlyOnce()
        => Gen.Int[1, 5].Select(Gen.Int[1, 5], Gen.Int[2, 8]).SampleAsync(static async (side, overlap, height) => {
            int width = 4 * side + overlap;
            using PlaneSurface face = new(Plane.WorldYZ, new Interval(0, width), new Interval(0, height));
            using PlaneSurface left = new(Plane.WorldYZ, new Interval(side, 2 * side + overlap), new Interval(-1, height + 1));
            using PlaneSurface right = new(Plane.WorldYZ, new Interval(2 * side, width - side), new Interval(-1, height + 1));
            using Brep source = face.ToBrep();
            using Brep one = left.ToBrep();
            using Brep two = right.ToBrep();
            using Shapes<Brep> split = await RhinoHost.RunAsync(new SolidBoolean(SetOperation.Split) { Planar = Plane.WorldYZ }
                .Run(ModelGrid.Model, new Operands<Brep>([source], [one, two])));
            Assert.Equal(width * height, split.Values.Sum(static part => part.GetArea()), 2d * (width + height) * ModelGrid.Model.Absolute);
            Assert.Collection(split.Values.Select(static part => part.GetArea()).Order(),
                area => Assert.Equal(side * height, area, ModelGrid.Model.Absolute),
                area => Assert.Equal(side * height, area, ModelGrid.Model.Absolute),
                area => Assert.Equal((width - 2 * side) * height, area, ModelGrid.Model.Absolute));
        }, iter: 12);

    private static readonly Gen<(Point3d Extent, Point3d Cut)> s_corner =
        from x in ModelGrid.Size
        from y in ModelGrid.Size
        from z in ModelGrid.Size
        from cut in ModelGrid.Fraction.Where(static t => t is >= 0.1 and <= 0.9).Array[3]
        select (Extent: new Point3d(x, y, z), Cut: new Point3d(x * cut[0], y * cut[1], z * cut[2]));
}
