using Rasm.RhinoCommon.Modeling;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Modeling.Solids;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class GeometrySplitTests {
    [Fact]
    public async Task DisjointPiecesReturnEachSolidWithItsOwnOriginalFacesAndVolume() {
        using Brep joined = new BoundingBox(0, 0, 0, 2, 3, 4).ToBrep();
        Assert.NotNull(joined);
        using Brep right = new BoundingBox(10, 0, 0, 13, 4, 5).ToBrep();
        Assert.NotNull(right);
        right.Flip();
        Assert.Equal(BrepSolidOrientation.Inward, right.SolidOrientation);
        joined.Append(right);
        using SplitShapes<Brep> pieces = await RhinoHost.RunAsync(GeometrySplit.Disjoint.Run<Brep>(ModelGrid.Model, joined));
        Assert.Equal(2, pieces.Values.Count);
        Assert.Equal(2, pieces.Sources.Count);
        Assert.All(pieces.Values.Zip(pieces.Sources, static (piece, faces) => (Piece: piece, Faces: faces))
            .OrderBy(static entry => entry.Piece.GetBoundingBox(accurate: true).Min.X), static (entry, index) => {
                Assert.True(entry.Piece.IsValidWithLog(out string pieceLog), pieceLog);
                Assert.Equal(BrepSolidOrientation.Outward, entry.Piece.SolidOrientation);
                Assert.Equal(index is 0 ? 24d : 60d, entry.Piece.GetVolume(), entry.Piece.GetArea() * ModelGrid.Model.Absolute);
                Assert.Equal(Enumerable.Range(6 * index, 6), entry.Faces.Order());
            });
        Assert.Equal(12, joined.Faces.Count);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task APlaneLeavesTwoHalvesOfABlockClosedUnlessTheyAreAskedForOpen(bool cap) {
        using Brep block = new BoundingBox(0, 0, 0, 8, 6, 4).ToBrep();
        Assert.NotNull(block);
        using SplitShapes<Brep> halves = await RhinoHost.RunAsync(new GeometrySplit.Trim(new Plane(new Point3d(3, 0, 0), Vector3d.XAxis)) { Cap = cap }.Run<Brep>(ModelGrid.Model, block));
        Brep below = Assert.Single(halves.Values);
        Brep above = Assert.Single(halves.CutAway);
        Assert.Equal((cap, cap), (below.IsSolid, above.IsSolid));
        Assert.Equal(2d * 3d * 10d + (cap ? 48d : 24d), below.GetArea(), 40d * ModelGrid.Model.Absolute);
        Assert.Equal(2d * 5d * 10d + (cap ? 48d : 24d), above.GetArea(), 40d * ModelGrid.Model.Absolute);
    }

    [Fact]
    public async Task WireCutThroughAnInteriorRectanglePartitionsTheSolidIntoAnalyticVolumes() {
        using Brep source = new BoundingBox(0, 0, 0, 8, 6, 4).ToBrep();
        Assert.NotNull(source);
        using PolylineCurve boundary = new(new Rectangle3d(Plane.WorldXY, new Interval(2, 5), new Interval(1, 3)).ToPolyline());
        using SplitShapes<Brep> pieces = await RhinoHost.RunAsync(new GeometrySplit.ByWire(IterableNE.create<Curve>(boundary), Vector3d.ZAxis) { SplitKinkyFaces = true }
            .Run<Brep>(ModelGrid.Model, source));
        Brep remaining = Assert.Single(pieces.Values);
        Brep removed = Assert.Single(pieces.CutAway);
        Assert.True(remaining.IsValidWithLog(out string remainingLog), remainingLog);
        Assert.True(removed.IsValidWithLog(out string removedLog), removedLog);
        Assert.True(remaining.IsSolid);
        Assert.True(removed.IsSolid);
        Assert.Equal(168d, remaining.GetVolume(), remaining.GetArea() * ModelGrid.Model.Absolute);
        Assert.Equal(24d, removed.GetVolume(), removed.GetArea() * ModelGrid.Model.Absolute);
        Assert.Equal(192d, source.GetVolume(), source.GetArea() * ModelGrid.Model.Absolute);
        Point3d insideCut = new(3, 2, 2);
        Assert.False(remaining.IsPointInside(insideCut, ModelGrid.Model.Absolute, strictlyIn: true));
        Assert.True(removed.IsPointInside(insideCut, ModelGrid.Model.Absolute, strictlyIn: true));
    }
}
