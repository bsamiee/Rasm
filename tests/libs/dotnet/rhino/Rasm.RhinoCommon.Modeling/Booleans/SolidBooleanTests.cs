using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Analysis;
using Rasm.RhinoCommon.Modeling.Booleans;
using Rasm.RhinoCommon.Modeling.Meshes;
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
            RhinoHost.PointsClose(Point3d.Origin, bounds.Min, ModelGrid.Model.Absolute);
            RhinoHost.PointsClose(corner.Extent, bounds.Max, ModelGrid.Model.Absolute);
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
                point => RhinoHost.PointsClose(first, point, ModelGrid.Model.Absolute),
                point => RhinoHost.PointsClose(last, point, ModelGrid.Model.Absolute));
        }, iter: 12);

    [Fact]
    public async Task CuttingAwayAnEntireWorkpieceLeavesTheOtherPiecesWithTheirOriginalOwner() {
        using Brep erased = new Box(new BoundingBox(1, 6, 1, 2, 7, 2)).ToBrep();
        using Brep wall = new Box(new BoundingBox(-5, -1, 0, 8, 4, 3)).ToBrep();
        using Brep cutter = new Box(new BoundingBox(0, -2, -1, 3, 8, 4)).ToBrep();
        using Shapes<Brep> result = await RhinoHost.RunAsync(new SolidBoolean(SetOperation.Difference)
            .Run(ModelGrid.Model, new Operands<Brep>([erased, wall], [cutter])));
        Assert.Equal(Seq(Seq(1), Seq(1)), result.Sources);
        Assert.Equal(Seq(0), Assert.Single(result.Findings.OfType<Finding.Unused>()).Inputs);
        Assert.Equal(2, result.Values.Count);
        Assert.All(result.Values.OrderBy(static piece => piece.GetBoundingBox(true).Min.X), static (piece, at) => {
            using VolumeMassProperties mass = VolumeMassProperties.Compute(piece);
            Assert.Equal(75d, mass.Volume, ModelGrid.Model.Absolute);
            RhinoHost.PointsClose(new Point3d(at == 0 ? -2.5d : 5.5d, 1.5d, 1.5d), mass.Centroid, ModelGrid.Model.Absolute);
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
            using Brep one = left.ToBrep();
            using Brep two = right.ToBrep();
            using Shapes<Brep> split = await RhinoHost.RunAsync(new SolidBoolean(SetOperation.Split) { Planar = Plane.WorldYZ }
                .Run(ModelGrid.Model, new Operands<Brep>([source], [one, two])));
            Assert.Equal(Seq(Seq(0), Seq(0), Seq(0)), split.Sources);
            Assert.Equal(3, split.Values.Count);
            Assert.All(split.Values.Take(2).OrderBy(static part => part.GetBoundingBox(true).Min.Y), (part, index) => {
                using AreaMassProperties region = AreaMassProperties.Compute(part);
                Assert.Equal(side * height, region.Area, ModelGrid.Model.Absolute);
                RhinoHost.PointsClose(new Point3d(0, index == 0 ? side / 2d : width - side / 2d, height / 2d), region.Centroid, ModelGrid.Model.Absolute);
            });
            Assert.Equal((width - 2 * side) * height, split.Values[2].GetArea(), ModelGrid.Model.Absolute);
        }, iter: 12);

    private static readonly Gen<(Point3d Extent, Point3d Cut)> s_corner =
        from x in ModelGrid.Size
        from y in ModelGrid.Size
        from z in ModelGrid.Size
        from cut in ModelGrid.Fraction.Where(static t => t is >= 0.1 and <= 0.9).Array[3]
        select (Extent: new Point3d(x, y, z), Cut: new Point3d(x * cut[0], y * cut[1], z * cut[2]));

    [Fact]
    public async Task PlanarBooleansCannotSilentlyIgnoreNonManifoldMode() {
        using PlaneSurface surface = new(Plane.WorldXY, new Interval(0, 4), new Interval(0, 2));
        using Brep sheet = surface.ToBrep();
        SolidBoolean union = new(SetOperation.Union) { Planar = Some(Plane.WorldXY), ManifoldOnly = false };
        _ = await Expect.FailReasonAsync(union.Run(ModelGrid.Model, new Operands<Brep>([sheet])), RhinoReason.Unsupported);
    }

    [Fact]
    public async Task IntersectingClosedMeshesKeepsOnlyTheCommonCuboid() {
        using Mesh left = Mesh.CreateFromBox(new BoundingBox(0, 0, 0, 8, 6, 4), 1, 1, 1);
        using Mesh right = Mesh.CreateFromBox(new BoundingBox(5, 1, -2, 12, 8, 2), 1, 1, 1);
        using MeshBooleanShapes result = await RhinoHost.RunAsync(new MeshBoolean(SetOperation.Intersection).Run(ModelGrid.Model, new Operands<Mesh>([left], [right])));
        Mesh common = Assert.Single(result.Values);
        Assert.True(common.IsClosed);
        using VolumeMassProperties volume = VolumeMassProperties.Compute(common);
        Assert.Equal(30d, volume.Volume, ModelGrid.Model.Absolute);
        RhinoHost.PointsClose(new Point3d(6.5, 3.5, 1), volume.Centroid, ModelGrid.Model.Absolute);
    }

    [Fact]
    public async Task MeshUnionRefusesSplitOnlyCoplanarSettings() {
        using Mesh solid = Mesh.CreateFromBox(new BoundingBox(0, 0, 0, 4, 3, 2), 1, 1, 1);
        MeshBoolean union = new(SetOperation.Union) { Cutting = new MeshCutting { Coplanar = Some(CoplanarCuts.Split) } };
        _ = await Expect.FailReasonAsync(union.Run(ModelGrid.Model, new Operands<Mesh>([solid])), RhinoReason.Unsupported);
    }

    [Fact]
    public async Task ARegionSelectedInsideAnAnnulusNamesItsOuterBoundaryAndItsHole() {
        using ArcCurve hole = new(new Circle(2d));
        using ArcCurve outer = new(new Circle(5d));
        RegionBoolean.Bounded bounded = new(Plane.WorldXY) { Around = [new(3, 0, 0)] };
        using RegionShapes selected = await RhinoHost.RunAsync(bounded.Run(ModelGrid.Model, new Operands<Curve>([hole, outer])));
        (Seq<int> boundaries, Seq<int> points) = Assert.Single(selected.Regions);
        Assert.Equal(Seq(0), points);
        Assert.Equal([0, 1], boundaries.Order());
        Assert.Equal(2, selected.Values.Count);
        Assert.Equal(2, selected.Sources.Count);
        Assert.All(boundaries, index => {
            Curve boundary = selected.Values[index];
            int source = Assert.Single(selected.Sources[index]);
            Assert.Equal(source == 0 ? 2d : 5d, boundary.GetLength() / double.Tau, ModelGrid.Model.Absolute);
            Assert.NotEmpty(selected.Segments[index]);
            Assert.All(selected.Segments[index], segment => Assert.Equal(source, segment.Curve));
        });
        Assert.Equal([0, 1], selected.Sources.Flatten().Order());
    }
}
