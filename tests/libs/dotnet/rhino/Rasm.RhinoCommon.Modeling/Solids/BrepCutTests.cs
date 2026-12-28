using Rasm.RhinoCommon.Modeling.Solids;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Solids;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class BrepCutTests {
    [Fact]
    public async Task EachDisjointSolidComesBackFacingOutWithTheFacesItHad() {
        using Brep joined = new BoundingBox(0, 0, 0, 2, 3, 4).ToBrep();
        Assert.NotNull(joined);
        using Brep right = new BoundingBox(10, 0, 0, 13, 4, 5).ToBrep();
        Assert.NotNull(right);
        right.Flip();
        joined.Append(right);
        using BrepPieces pieces = await RhinoHost.RunAsync(BrepCut.Disjoint.Run(ModelGrid.Model, joined));
        Assert.Equal(2, pieces.Values.Count);
        Assert.All(pieces.Values.Zip(pieces.Sources).OrderBy(static row => row.First.GetBoundingBox(accurate: true).Min.X), static (row, index) => {
            Assert.Equal(BrepSolidOrientation.Outward, row.First.SolidOrientation);
            Assert.Equal(index is 0 ? 24d : 60d, row.First.GetVolume(), row.First.GetArea() * ModelGrid.Model.Absolute);
            Assert.Equal(Enumerable.Range(6 * index, 6), row.Second.Order());
        });
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task APlaneLeavesTwoHalvesOfABlockClosedUnlessTheyAreAskedForOpen(bool cap) {
        using Brep block = new BoundingBox(0, 0, 0, 8, 6, 4).ToBrep();
        using BrepPieces halves = await RhinoHost.RunAsync(new BrepCut.ByPlane(new Plane(new Point3d(3, 0, 0), Vector3d.XAxis)) { Cap = cap }.Run(ModelGrid.Model, block));
        Brep below = Assert.Single(halves.Values);
        Brep above = Assert.Single(halves.CutAway);
        Assert.Equal((cap, cap), (below.IsSolid, above.IsSolid));
        Assert.Equal(2d * 3d * 10d + (cap ? 48d : 24d), below.GetArea(), 40d * ModelGrid.Model.Absolute);
        Assert.Equal(2d * 5d * 10d + (cap ? 48d : 24d), above.GetArea(), 40d * ModelGrid.Model.Absolute);
    }

    [Fact]
    public async Task AWireCutKeepsWhatIsLeftApartFromWhatFallsOut() {
        using Brep block = new BoundingBox(0, 0, 0, 8, 6, 4).ToBrep();
        using PolylineCurve boundary = new(new Rectangle3d(Plane.WorldXY, new Interval(2, 5), new Interval(1, 3)).ToPolyline());
        using BrepPieces pieces = await RhinoHost.RunAsync(
            new BrepCut.ByWire(new WireCutter.Closed(IterableNE.create<Curve>(boundary)), Vector3d.ZAxis) { SplitKinkyFaces = true }.Run(ModelGrid.Model, block));
        (Brep left, Brep core) = (Assert.Single(pieces.Values), Assert.Single(pieces.CutAway));
        Assert.Equal((true, true), (left.IsSolid, core.IsSolid));
        Assert.Equal(168d, left.GetVolume(), left.GetArea() * ModelGrid.Model.Absolute);
        Assert.Equal(24d, core.GetVolume(), core.GetArea() * ModelGrid.Model.Absolute);
    }
}
