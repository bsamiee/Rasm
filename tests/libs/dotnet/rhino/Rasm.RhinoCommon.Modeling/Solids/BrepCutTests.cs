using Rasm.RhinoCommon.Modeling.Solids;
using Xunit;
using Xunit.Sdk;

namespace Rasm.RhinoCommon.Modeling.Tests.Solids;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class BrepCutTests {
    [Fact]
    public async Task DisjointPiecesReturnEachSolidWithItsOwnOriginalFacesAndVolume() {
        using Brep joined = new BoundingBox(0, 0, 0, 2, 3, 4).ToBrep() ?? throw NotNullException.ForNullValue();
        using Brep right = new BoundingBox(10, 0, 0, 13, 4, 5).ToBrep() ?? throw NotNullException.ForNullValue();
        right.Flip();
        Assert.Equal(BrepSolidOrientation.Inward, right.SolidOrientation);
        joined.Append(right);
        using BrepPieces pieces = await RhinoHost.RunAsync(new BrepCut.IntoPieces(new BrepPartition.Disjoint()).Run(ModelGrid.Model, joined));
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

    [Fact]
    public async Task WireCutThroughAnInteriorRectanglePartitionsTheSolidIntoAnalyticVolumes() {
        using Brep source = new BoundingBox(0, 0, 0, 8, 6, 4).ToBrep() ?? throw NotNullException.ForNullValue();
        using PolylineCurve boundary = new(new Rectangle3d(Plane.WorldXY, new Interval(2, 5), new Interval(1, 3)).ToPolyline());
        using BrepPieces pieces = await RhinoHost.RunAsync(new BrepCut.ByWire(new WireCutter.Closed(IterableNE.create<Curve>(boundary)), Vector3d.ZAxis) { SplitKinkyFaces = true }
            .Run(ModelGrid.Model, source));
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
