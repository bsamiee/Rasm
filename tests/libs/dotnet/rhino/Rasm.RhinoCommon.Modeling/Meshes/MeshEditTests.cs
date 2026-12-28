using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Modeling.Meshes;
using Rhino.Geometry.MeshRefinements;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Meshes;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MeshEditTests {

    // --- [SCANS]

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task ShortHolesCloseWithTheirNeighborsFacingWhileTheRimOfTheScanStaysOpen(bool reversed) {
        using Mesh scan = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(0, 6), new Interval(0, 6), 6, 6);
        Conversions.Present(reversed, scan).Iter(static mesh => mesh.Flip(vertexNormals: true, faceNormals: true, faceOrientation: true));
        Assert.Equal(1, scan.Faces.DeleteFaces([14]));
        using Mesh closed = await RhinoHost.RunAsync(new MeshEdit.FillHoles { Longest = Some(5d) }.Run(ModelGrid.Model, scan));
        Assert.Equal(24d, Assert.Single(await RhinoHost.RunAsync(MeshBoundary.Of(closed))).Length, ModelGrid.Model.Absolute);
        Assert.Equal(37, closed.Faces.Count);
        Assert.True(closed.FaceNormals.ComputeFaceNormals());
        Assert.All(closed.FaceNormals, normal => Assert.Equal(reversed ? -1f : 1f, normal.Z));
    }

    [Fact]
    public async Task LooseShellsGoByTheirSizeAcross() {
        using Mesh scan = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(0, 6), new Interval(0, 6), 1, 1);
        using Mesh speck = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(20, 21), new Interval(0, 1), 3, 3);
        scan.Append(speck);
        using Mesh kept = await RhinoHost.RunAsync(new MeshEdit.CullShells(2d).Run(ModelGrid.Model, scan));
        Assert.Equal(6d, kept.GetBoundingBox(accurate: true).Max.X);
        Assert.Single(kept.Faces);
        _ = await Expect.FailReasonAsync(new MeshEdit.CullShells(2d) { Faces = 2 }.Run(ModelGrid.Model, scan), RhinoReason.Missing);
    }

    // --- [SHAPE]

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task ReliefMovesUnweldedCornersTogether(bool precise) {
        using Mesh box = Mesh.CreateFromBox(new BoundingBox(-2, -2, -2, 2, 2, 2), 1, 1, 1);
        box.Unweld(0.5d, modifyNormals: true);
        box.Vertices.UseDoublePrecisionVertices = precise;
        MeshField heights = MeshField.Validated(box, MeshVertexSpace.TopologyVertex, toSeq(Enumerable.Repeat(double.Sqrt(3d), 8))).ThrowIfFail();
        using Mesh raised = await RhinoHost.RunAsync(new MeshEdit.Displace(heights).Run(ModelGrid.Model, box));
        Assert.True(raised.IsClosed);
        Assert.Equal(precise, raised.Vertices.UseDoublePrecisionVertices);
        Assert.Equal(216d, Math.Abs(raised.Volume()), 216d * ModelGrid.Model.Absolute);
        Assert.Equal(64d, Math.Abs(box.Volume()), 64d * ModelGrid.Model.Absolute);
    }

    [Theory]
    [InlineData(true, 2)]
    [InlineData(false, 1)]
    public async Task AFixedBoundaryKeepsItsDoublePrecisionCornersAndIsDividedExactly(bool loop, int level) {
        const double X = (1 << 24) + 1d;
        Point3d[] corners = [new(X, 0, 0), new(X + 16, 0, 0), new(X, 12, 0)];
        using Mesh input = new();
        input.Vertices.UseDoublePrecisionVertices = true;
        input.Vertices.AddVertices(corners);
        input.Faces.AddFace(0, 1, 2);
        Assert.Equal(corners, input.Vertices.ToPoint3dArray());
        (Mesh made, Seq<int> vertices) = await RhinoHost.RunAsync(new MeshEdit.Refine(level) {
            Loop = Conversions.Present(loop, LoopFormula.Loop),
            NakedEdges = CreaseEdges.NakedFixed,
        }.Tracked(input));
        using Mesh refined = made;
        Assert.Equal(corners, vertices.Map(refined.Vertices.Point3dAt).AsEnumerable());
        double pieces = 1 << level;
        bool[] naked = refined.GetNakedEdgePointStatus();
        Assert.Equal(
            (from side in Enumerable.Range(0, 3)
             from step in Enumerable.Range(0, 1 << level)
             select corners[side] + step / pieces * (corners[(side + 1) % 3] - corners[side])).Order(),
            refined.Vertices.ToPoint3dArray().Where((_, index) => naked[index]).Order());
    }
}
