using System.Collections.Generic;
using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Modeling.Meshes;
using Rhino.Geometry.MeshRefinements;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Meshes;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MeshEditTests {
    private static Mesh WithFaces(Point3d[] vertices, IEnumerable<MeshFace> faces) {
        Mesh mesh = new();
        mesh.Vertices.AddVertices(vertices);
        mesh.Faces.AddFaces(faces);
        return mesh;
    }

    // --- [TOPOLOGY]

    [Fact]
    public async Task ARejectedSplitCannotLeaveAnEarlierCutOnTheEdge() {
        using Mesh sheet = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(0, 4), new Interval(0, 3), 1, 1);
        Fault<RhinoReason> fault = await Expect.FailReasonAsync(
            new MeshEdit.SplitEdge(0, Seq(0.25d, 1.1d)).Stepped(ModelGrid.Model).Run(sheet), RhinoReason.OutOfRange);
        Assert.Equal(Some(1), fault.Index);
        Assert.Equal(4, sheet.Vertices.Count);
        Assert.Single(sheet.Faces);
    }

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
        using Mesh closed = await RhinoHost.RunAsync(new MeshEdit.Patch(patch).Run(ModelGrid.Model, open));
        Assert.True(closed.IsValidWithLog(out string log), log);
        Assert.True(closed.IsClosed);
        Assert.Equal(4, closed.Faces.Count);
        Assert.Equal(4d, Math.Abs(closed.Volume()), 32d * ModelGrid.Model.Absolute);
        Assert.Equal(3, open.Faces.Count);
    }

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

    // --- [REFINEMENT]

    [Fact]
    public Task LoopRefinementKeepsTheBoundaryFixedAtEveryLevel()
        => Gen.Int[1, 3].Select(Gen.Int[4, 12], Gen.Int[3, 9]).SampleAsync(static async (level, width, height) => {
            Point3d[] corners = [Point3d.Origin, new(width, 0, 0), new(0, height, 0)];
            using Mesh input = WithFaces(corners, [new MeshFace(0, 1, 2)]);
            using Mesh refined = await RhinoHost.RunAsync(new MeshEdit.Refine(LoopFormula.Loop, level) {
                NakedEdges = CreaseEdges.NakedFixed,
            }.Run(ModelGrid.Model, input));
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
}

public sealed class MeshSelectionTests {
    [Fact]
    public async Task RidgeGrowthReportsAnInvalidPreviousPickEvenWhenTheNewEdgeExists() {
        using Mesh sheet = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(0, 4), new Interval(0, 3), 1, 1);
        MeshSelection selection = new MeshSelection.EdgeRidge(1, [0, sheet.TopologyEdges.Count]) { Iterative = true };
        Fault<RhinoReason> fault = await Expect.FailReasonAsync(selection.Extended(sheet), RhinoReason.OutOfRange);
        Assert.Equal(Some(1), fault.Index);
    }

    [Fact]
    public Task IterativeFaceSelectionContinuesAwayFromThePreviousPickUntilTheBoundary()
        => Gen.Int[5, 12].Select(Gen.Int[5, 12], Gen.Bool, Gen.Bool).SampleAsync(static async (width, height, across, forward) => {
            using Mesh mesh = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(0, width), new Interval(0, height), width, height);
            Vector3d step = (forward ? 1d : -1d) * (across ? Vector3d.XAxis : Vector3d.YAxis);
            Point3d center = new(width / 2 + 0.5, height / 2 + 0.5, 0);
            int[] faces = [.. Enumerable.Range(0, mesh.Faces.Count)];
            int start = faces.Single(face => mesh.Faces.GetFaceCenter(face) == center - step);
            int selected = faces.Single(face => mesh.Faces.GetFaceCenter(face) == center);
            Seq<int> extension = await RhinoHost.RunAsync(new MeshSelection.FaceLoop(selected, [start]) { Iterative = true }.Extended(mesh));
            Point3d[] expected = [.. faces.Select(mesh.Faces.GetFaceCenter)
                .Where(point => (point - center) * step > 0d && Vector3d.CrossProduct(point - center, step).IsZero)
                .OrderBy(point => point.DistanceTo(center))];
            Assert.Equal(expected, extension.Select(mesh.Faces.GetFaceCenter));
        }, iter: 24);
}
