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
            new GeometryEdit.SplitEdge(new ComponentIndex(ComponentIndexType.MeshTopologyEdge, 0), 0.25d, 1.1d).Stepped(ModelGrid.Model).Run(sheet), RhinoReason.OutOfRange);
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
        MeshEdit.Patch patch = new(new ComponentIndex(ComponentIndexType.MeshVertex, 0), new ComponentIndex(kind, index), new ComponentIndex(ComponentIndexType.MeshVertex, 3));
        RhinoReason reason = kind is ComponentIndexType.MeshVertex ? RhinoReason.OutOfRange : RhinoReason.Mismatched;
        Fault<RhinoReason> fault = await Expect.FailReasonAsync(patch.Stepped(ModelGrid.Model).Run(sheet), reason);
        Assert.Equal(Some(1), fault.Index);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task DuplicatePicksPreserveTheInvalidDeletionIndex(bool ngon) {
        using Mesh sheet = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(0, 4), new Interval(0, 3), 2, 1);
        Assert.Equal(1, sheet.Ngons.AddPlanarNgons(ModelGrid.Model.Absolute));
        GeometryEdit remove = ngon ? new MeshEdit.RemoveNgons { Ngons = [0, 0, 1] }
            : new GeometryEdit.Delete(Seq(0, 0, 2).Map(static face => new ComponentIndex(ComponentIndexType.MeshFace, face)));
        Fault<RhinoReason> fault = await Expect.FailReasonAsync(remove.Stepped(ModelGrid.Model).Run(sheet), RhinoReason.OutOfRange);
        Assert.Equal(Some(2), fault.Index);
    }

    [Fact]
    public async Task ThreeVertexPatchClosesTheOneMissingTetrahedralFace() {
        using Mesh open = WithFaces([new(0, 0, 0), new(4, 0, 0), new(0, 3, 0), new(0, 0, 2)], [new(0, 2, 1), new(0, 1, 3), new(2, 0, 3)]);
        MeshEdit.Patch patch = new(new ComponentIndex(ComponentIndexType.MeshVertex, 1), new ComponentIndex(ComponentIndexType.MeshVertex, 2), new ComponentIndex(ComponentIndexType.MeshVertex, 3));
        using Mesh closed = await RhinoHost.RunAsync(patch.Run<Mesh>(ModelGrid.Model, open));
        Assert.True(closed.IsValidWithLog(out string log), log);
        Assert.True(closed.IsClosed);
        Assert.Equal(4, closed.Faces.Count);
        Assert.Equal(4d, Math.Abs(closed.Volume()), 32d * ModelGrid.Model.Absolute);
        Assert.Equal(3, open.Faces.Count);
    }

    // --- [WALLS]

    [Fact]
    public async Task AnObliqueOffsetUsesOnlyTheNormalComponentForVolume() {
        using Mesh sheet = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(0, 4), new Interval(0, 3), 1, 1);
        GeometryEdit.Offset offset = new(5d) { Direction = Some(new Vector3d(0, 0.6, 0.8)), Solid = true };
        using EditShapes result = await RhinoHost.RunAsync(offset.Tracked(ModelGrid.Model, sheet));
        Mesh prism = Assert.IsType<Mesh>(Assert.Single(result.Values));
        Assert.True(prism.IsClosed);
        Assert.Equal(1, prism.SolidOrientation());
        Assert.Equal(48d, Math.Abs(prism.Volume()), 94d * ModelGrid.Model.Absolute);
        RhinoHost.PointsClose(new Point3d(4, 6, 4), prism.GetBoundingBox(accurate: true).Max, ModelGrid.Model.Absolute);
        Assert.Equal(4, result.Added.Count);
        Assert.Distinct(result.Added);
        Assert.All(result.Added, wall => Assert.Equal(2d, prism.Faces.GetFaceCenter(wall.Index).Z, ModelGrid.Model.Absolute));
    }

    [Fact]
    public async Task ExtrudingOneQuadMovesItsFaceAndReportsTheNewSideWalls() {
        using Mesh sheet = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(0, 4), new Interval(0, 3), 1, 1);
        using EditShapes walled = await RhinoHost.RunAsync(new GeometryEdit.Extrude(new Vector3d(0, 0, 5)) {
            Parts = [new(ComponentIndexType.MeshFace, 0)],
            KeepOriginalFaces = true,
            FaceDirection = MeshExtruderFaceDirectionMode.OrientClosedFrontOut,
        }.Tracked(ModelGrid.Model, sheet));
        Mesh prism = Assert.IsType<Mesh>(Assert.Single(walled.Values));
        Assert.True(prism.IsValidWithLog(out string log), log);
        Assert.True(prism.IsClosed);
        Assert.Equal(60d, Math.Abs(prism.Volume()), 94d * ModelGrid.Model.Absolute);
        Assert.Equal(4, walled.Added.Count);
        Assert.Distinct(walled.Added);
        Assert.All(walled.Added, wall => Assert.Equal(2.5d, prism.Faces.GetFaceCenter(wall.Index).Z, ModelGrid.Model.Absolute));
        Assert.Contains(walled.Moved, component => component.ComponentIndexType is ComponentIndexType.MeshFace
            && Math.Abs(prism.Faces.GetFaceCenter(component.Index).Z - 5d) <= ModelGrid.Model.Absolute);
        Assert.Equal(0d, sheet.GetBoundingBox(accurate: true).Max.Z);
    }

    // --- [REFINEMENT]

    [Fact]
    public Task LoopRefinementKeepsTheBoundaryFixedAtEveryLevel()
        => Gen.Int[1, 3].Select(Gen.Int[4, 12], Gen.Int[3, 9]).SampleAsync(static async (level, width, height) => {
            Point3d[] corners = [Point3d.Origin, new(width, 0, 0), new(0, height, 0)];
            using Mesh input = WithFaces(corners, [new MeshFace(0, 1, 2)]);
            using Mesh refined = await RhinoHost.RunAsync(new MeshEdit.Refine(level) {
                Loop = Some(LoopFormula.Loop),
                NakedEdges = CreaseEdges.NakedFixed,
            }.Run<Mesh>(ModelGrid.Model, input));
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
        using EditShapes made = await RhinoHost.RunAsync(new MeshEdit.Refine(1) {
            Loop = Conversions.Present(loop, LoopFormula.Loop),
            NakedEdges = CreaseEdges.NakedFixed,
        }.Tracked(ModelGrid.Model, input));
        Mesh refined = Assert.IsType<Mesh>(Assert.Single(made.Values));
        Seq<int> vertices = made.Correspondence.ToSeq().Bind(static held => held.Pairs).Map(static pair => pair.Target.Index).Strict();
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
        MeshSelection selection = new(new ComponentIndex(ComponentIndexType.MeshTopologyEdge, 1), [0, sheet.TopologyEdges.Count]) { Iterative = true };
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
            Seq<int> extension = await RhinoHost.RunAsync(new MeshSelection(new ComponentIndex(ComponentIndexType.MeshFace, selected), [start]) { Iterative = true }.Extended(mesh));
            Point3d[] expected = [.. faces.Select(mesh.Faces.GetFaceCenter)
                .Where(point => (point - center) * step > 0d && Vector3d.CrossProduct(point - center, step).IsZero)
                .OrderBy(point => point.DistanceTo(center))];
            Assert.Equal(expected, extension.Select(mesh.Faces.GetFaceCenter));
        }, iter: 24);
}
