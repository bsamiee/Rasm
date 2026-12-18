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

    [Fact]
    public Task AFacePatchNamesTheInvalidVertexPick()
        => Gen.OneOf((ComponentIndexType.MeshFace, 0, RhinoReason.Mismatched),
                (ComponentIndexType.MeshTopologyEdge, 1, RhinoReason.Mismatched),
                (ComponentIndexType.MeshVertex, -1, RhinoReason.OutOfRange),
                (ComponentIndexType.MeshVertex, 4, RhinoReason.OutOfRange))
            .SampleAsync(static async pick => {
                using Mesh sheet = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(0, 4), new Interval(0, 3), 1, 1);
                (ComponentIndexType kind, int index, RhinoReason reason) = pick;
                FacePatch patch = new FacePatch.ThreeVertices(new(ComponentIndexType.MeshVertex, 0), new(kind, index), new(ComponentIndexType.MeshVertex, 3));
                Fault<RhinoReason> fault = await Expect.FailReasonAsync(new MeshEdit.Patch(patch).Stepped(ModelGrid.Model).Run(sheet), reason);
                Assert.Equal(Some(1), fault.Index);
            }, iter: 24);

    [Fact]
    public async Task ThreeVertexPatchClosesTheOneMissingTetrahedralFace() {
        using Mesh open = WithFaces([new(0, 0, 0), new(4, 0, 0), new(0, 3, 0), new(0, 0, 2)], [new(0, 2, 1), new(0, 1, 3), new(2, 0, 3)]);
        FacePatch patch = new FacePatch.ThreeVertices(new(ComponentIndexType.MeshVertex, 1), new(ComponentIndexType.MeshVertex, 2), new(ComponentIndexType.MeshVertex, 3));
        using Mesh closed = await RhinoHost.RunAsync(new MeshEdit.Patch(patch).Run(ModelGrid.Model, open).Bind(static made => made.Only));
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
            using Mesh refined = await RhinoHost.RunAsync(new MeshEdit.Refine(new Refinement.Loop(LoopFormula.Loop), level) {
                NakedEdges = CreaseEdges.NakedFixed,
            }.Run(ModelGrid.Model, input).Bind(static made => made.Only));
            Polyline boundary = Assert.Single(refined.GetNakedEdges());
            Assert.Equal(width + height + double.Hypot(width, height), boundary.Length, ModelGrid.Model.Absolute);
            Assert.All(corners, point => Assert.Contains(point, boundary));
            Assert.Equal(1 << (2 * level), refined.Faces.TriangleCount);
        }, iter: 16);

    [Fact]
    public async Task FixedLoopRefinementKeepsDoublePrecisionBoundaryVerticesExact() {
        const double Offset = 1 << 24;
        Point3d[] corners = [new(Offset + 1d, 0, 0), new(Offset + 5d, 0, 0), new(Offset + 1d, 3, 0)];
        using Mesh input = WithFaces(corners, [new MeshFace(0, 1, 2)]);
        input.Vertices.UseDoublePrecisionVertices = true;
        Assert.All(corners, (corner, index) => Assert.True(input.Vertices.SetVertex(index, corner)));
        Assert.All(corners, (corner, index) => Assert.Equal(corner, input.Vertices.Point3dAt(index)));
        using Mesh refined = await RhinoHost.RunAsync(new MeshEdit.Refine(new Refinement.Loop(LoopFormula.Loop), 1) {
            NakedEdges = CreaseEdges.NakedFixed,
        }.Run(ModelGrid.Model, input).Bind(static made => made.Only));
        Assert.All(corners, (corner, index) => Assert.Equal(corner, refined.Vertices.Point3dAt(index)));
    }

    // --- [FACE_GEOMETRY]

    private static Mesh WithFaces(Point3d[] vertices, IEnumerable<MeshFace> faces) {
        Mesh mesh = new();
        mesh.Vertices.AddVertices(vertices);
        mesh.Faces.AddFaces(faces);
        return mesh;
    }
}
