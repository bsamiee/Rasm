using System.Collections.Generic;
using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Meshes;
using Rhino.Geometry.MeshRefinements;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Meshes;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MeshEditTests {

    // --- [SPLITS]

    [Fact]
    public async Task ARejectedSplitCannotLeaveAnEarlierCutOnTheEdge() {
        using Mesh sheet = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(0, 4), new Interval(0, 3), 1, 1);
        Fault<RhinoReason> fault = await Expect.FailReasonAsync(
            new MeshEdit.SplitEdge(0, [0.25d, 1.1d]).Stepped(ModelGrid.Model).Run(sheet), RhinoReason.OutOfRange);
        Assert.Equal(Some(1), fault.Index);
        Assert.Equal(4, sheet.Vertices.Count);
        Assert.Single(sheet.Faces);
    }

    // --- [PATCHES]

    [Theory]
    [InlineData(ComponentIndexType.MeshFace, 0)]
    [InlineData(ComponentIndexType.MeshTopologyEdge, 1)]
    [InlineData(ComponentIndexType.MeshVertex, -1)]
    [InlineData(ComponentIndexType.MeshVertex, 4)]
    public async Task AFacePatchNamesTheInvalidVertexPick(ComponentIndexType kind, int index) {
        using Mesh sheet = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(0, 4), new Interval(0, 3), 1, 1);
        FacePatch patch = (new ComponentIndex(ComponentIndexType.MeshVertex, 0), new ComponentIndex(kind, index), new ComponentIndex(ComponentIndexType.MeshVertex, 3));
        RhinoReason reason = kind is ComponentIndexType.MeshVertex ? RhinoReason.OutOfRange : RhinoReason.Mismatched;
        Fault<RhinoReason> fault = await Expect.FailReasonAsync(new MeshEdit.Patch(patch).Stepped(ModelGrid.Model).Run(sheet), reason);
        Assert.Equal(Some(1), fault.Index);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task DuplicatePicksPreserveTheInvalidDeletionIndex(bool ngon) {
        using Mesh sheet = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(0, 4), new Interval(0, 3), 2, 1);
        Assert.Equal(1, sheet.Ngons.AddPlanarNgons(ModelGrid.Model.Absolute));
        MeshEdit remove = ngon ? new MeshEdit.RemoveNgons { Ngons = [0, 0, 1] } : new MeshEdit.DeleteFaces([0, 0, 2]);
        Fault<RhinoReason> fault = await Expect.FailReasonAsync(remove.Stepped(ModelGrid.Model).Run(sheet), RhinoReason.OutOfRange);
        Assert.Equal(Some(2), fault.Index);
    }

    [Fact]
    public async Task ThreeVertexPatchClosesTheOneMissingTetrahedralFace() {
        using Mesh open = WithFaces([new(0, 0, 0), new(4, 0, 0), new(0, 3, 0), new(0, 0, 2)], [new(0, 2, 1), new(0, 1, 3), new(2, 0, 3)]);
        FacePatch patch = (new ComponentIndex(ComponentIndexType.MeshVertex, 1), new ComponentIndex(ComponentIndexType.MeshVertex, 2), new ComponentIndex(ComponentIndexType.MeshVertex, 3));
        using Mesh closed = await RhinoHost.RunAsync(new MeshEdit.Patch(patch).Single(ModelGrid.Model, open));
        Assert.True(closed.IsValidWithLog(out string log), log);
        Assert.True(closed.IsClosed);
        Assert.Equal(4, closed.Faces.Count);
        Assert.Equal(4d, Math.Abs(closed.Volume()), 32d * ModelGrid.Model.Absolute);
        Assert.Equal(3, open.Faces.Count);
    }

    // --- [REFINEMENT]

    [Fact]
    public Task LoopRefinementKeepsTheBoundaryFixedAtEveryLevel()
        => Gen.Int[1, 3].Select(Gen.Int[4, 12], Gen.Int[3, 9]).SampleAsync(static async (level, width, height) => {
            Point3d[] corners = [Point3d.Origin, new(width, 0, 0), new(0, height, 0)];
            using Mesh input = WithFaces(corners, [new MeshFace(0, 1, 2)]);
            using Mesh refined = await RhinoHost.RunAsync(new MeshEdit.Refine(LoopFormula.Loop, level) {
                NakedEdges = CreaseEdges.NakedFixed,
            }.Single(ModelGrid.Model, input));
            Polyline boundary = Assert.Single(Assert.IsType<Polyline[]>(refined.GetNakedEdges()));
            Assert.Equal(width + height + double.Hypot(width, height), boundary.Length, ModelGrid.Model.Absolute);
            Assert.All(corners, point => Assert.Contains(point, boundary));
            Assert.Equal(1 << (2 * level), refined.Faces.TriangleCount);
        }, iter: 16);

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task FixedRefinementKeepsDoublePrecisionCornersAndEdgeMidpointsExact(bool loop) {
        const double X = (1 << 24) + 1d;
        Point3d[] corners = [new(X, 0, 0), new(X + 4, 0, 0), new(X, 3, 0)];
        using Mesh input = WithFaces(corners, [new MeshFace(0, 1, 2)]);
        input.Vertices.UseDoublePrecisionVertices = true;
        Assert.All(corners, (corner, index) => Assert.True(input.Vertices.SetVertex(index, corner)));
        Assert.Equal(corners, input.Vertices.ToPoint3dArray());
        Refinement scheme = loop ? LoopFormula.Loop : new Refinement.CatmullClark();
        (Mesh made, Seq<int> vertices) = await RhinoHost.RunAsync(new MeshEdit.Refine(scheme, 1) {
            NakedEdges = CreaseEdges.NakedFixed,
        }.Tracked(input));
        using Mesh refined = made;
        Assert.Equal(corners, vertices.Map(refined.Vertices.Point3dAt).AsEnumerable());
        Point3d[] boundary = [.. corners, new(X + 2, 0, 0), new(X + 2, 1.5, 0), new(X, 1.5, 0)];
        bool[] naked = refined.GetNakedEdgePointStatus();
        Assert.Equal(boundary.Order(), refined.Vertices.ToPoint3dArray().Where((_, index) => naked[index]).Order());
    }

    // --- [FACE_GEOMETRY]

    private static Mesh WithFaces(Point3d[] vertices, IEnumerable<MeshFace> faces) {
        Mesh mesh = new();
        mesh.Vertices.AddVertices(vertices);
        mesh.Faces.AddFaces(faces);
        return mesh;
    }
}
