using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Curves;
using Rasm.RhinoCommon.Modeling.SubDs;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests;

public sealed class SubDTests {
    [Fact]
    public Task LocalSubdivisionAddsAFacePointOnlyAtTheRequestedPersistentId()
        => Gen.Int[2, 6].Select(Gen.Int[0, 8]).SampleAsync(static async (bays, pick) => {
            using Mesh cage = Mesh.CreateFromBox(new BoundingBox(0, 0, 0, bays, 3, 2), bays, 1, 1);
            using SubD source = SubD.CreateFromMesh(cage);
            SubDFace[] faces = [.. source.Faces];
            SubDFace target = faces.Where(static (face, ordinal) => face.Id != ordinal).ElementAt(pick);
            Point3d[] centers = [.. faces.Select(static face => face.ControlNetCenterPoint)];
            (SubD value, Seq<ComponentIndex> added) = await RhinoHost.RunAsync(
                new SubDEdit.Subdivide { Faces = [target.Id] }.Adding(ModelGrid.Model, source));
            using SubD refined = value;
            SubDVertex middle = Assert.Single(refined.Vertices, vertex =>
                centers.Any(center => center.DistanceTo(vertex.ControlNetPoint) <= ModelGrid.Model.Absolute));
            Assert.InRange(middle.ControlNetPoint.DistanceTo(target.ControlNetCenterPoint), 0d, ModelGrid.Model.Absolute);
            Assert.Contains(middle.ComponentIndex(), added);
            Assert.Equal(centers, source.Faces.Select(static face => face.ControlNetCenterPoint));
        }, iter: 12);

    [Fact]
    public async Task ExtractedEdgesFollowTheLimitSurfaceAndKeepTheirOriginalIdsBeforeTheFirstRedraw() {
        using Mesh cage = Mesh.CreateFromBox(new BoundingBox(0, 0, 0, 4, 3, 2), 2, 2, 1);
        using SubD source = SubD.CreateFromMesh(cage);
        using Shapes<Curve> curves = await RhinoHost.RunAsync(new EdgeCurves(new EdgeFilter.All()).Run(ModelGrid.Model, source));
        source.UpdateSurfaceMeshCache(false);
        Assert.Equal(source.Edges.Select(static edge => edge.ComponentIndex().Index).Order(), curves.Sources.Select(static row => Assert.Single(row)).Order());
        Assert.Equal(curves.Sources.Count, curves.Values.Count);
        Assert.All(curves.Values, (curve, index) => {
            SubDEdge edge = source.Edges.Find(Assert.Single(curves.Sources[index]));
            Point3d start = edge.VertexFrom.SurfacePoint();
            Point3d end = edge.VertexTo.SurfacePoint();
            Assert.InRange(double.Min(
                curve.PointAtStart.DistanceTo(start) + curve.PointAtEnd.DistanceTo(end),
                curve.PointAtEnd.DistanceTo(start) + curve.PointAtStart.DistanceTo(end)), 0d, 2d * ModelGrid.Model.Absolute);
        });
    }

    [Fact]
    public async Task BridgingTwoEdgesOfOneBoundaryIsRepeatedAndLeavesItsFacesUntouched() {
        using SubD subd = Caps(new MeshFace(4, 5, 6, 7));
        uint[] bottomEdges = [.. subd.Edges.Where(static edge => AtHeight(edge, 0d)).Select(static edge => edge.Id)];

        Assert.Equal(4, bottomEdges.Length);
        SubDEdit.Bridge bridge = new(
            Assert.Single(await RhinoHost.RunAsync(SubDChain.Of(subd, new ChainSeed.Boundary(bottomEdges[0])))),
            Assert.Single(await RhinoHost.RunAsync(SubDChain.Of(subd, new ChainSeed.Boundary(bottomEdges[1])))));
        Fault<RhinoReason> fault = (await bridge.Run(ModelGrid.Model, subd).RequireFailureAsync()).Single<Fault<RhinoReason>>();
        Assert.Equal(RhinoReason.Repeated, fault.Reason);
        Assert.Equal((2, 8), (subd.Faces.Count, subd.Edges.Count));
    }

    [Fact]
    public async Task BridgingBoundariesWithUnequalEdgeCountsIsMismatched() {
        using SubD subd = Caps(new MeshFace(4, 5, 6));
        uint bottomEdge = subd.Edges.First(static edge => AtHeight(edge, 0d)).Id;
        uint topEdge = subd.Edges.First(static edge => AtHeight(edge, 8d)).Id;

        Assert.Equal(4, subd.Edges.Count(static edge => AtHeight(edge, 0d)));
        Assert.Equal(3, subd.Edges.Count(static edge => AtHeight(edge, 8d)));
        SubDEdit.Bridge bridge = new(
            Assert.Single(await RhinoHost.RunAsync(SubDChain.Of(subd, new ChainSeed.Boundary(bottomEdge)))),
            Assert.Single(await RhinoHost.RunAsync(SubDChain.Of(subd, new ChainSeed.Boundary(topEdge)))));
        Fault<RhinoReason> fault = (await bridge.Run(ModelGrid.Model, subd).RequireFailureAsync()).Single<Fault<RhinoReason>>();
        Assert.Equal(RhinoReason.Mismatched, fault.Reason);
        Assert.Equal((2, 7), (subd.Faces.Count, subd.Edges.Count));
    }

    [Fact]
    public async Task BridgingOppositelyOrientedLoopsPairsCorrespondingCornersAndClosesTheSubD() {
        using SubD caps = Caps(new MeshFace(4, 5, 6, 7));
        uint bottomEdge = caps.Edges.Single(static edge => AtHeight(edge, 0d) && edge.VertexFrom.ControlNetPoint.Y is 0d && edge.VertexTo.ControlNetPoint.Y is 0d).Id;
        uint topEdge = caps.Edges.Single(static edge => AtHeight(edge, 8d) && edge.VertexFrom.ControlNetPoint.Y is 0d && edge.VertexTo.ControlNetPoint.Y is 0d).Id;

        SubDEdit.Bridge bridge = new(
            Assert.Single(await RhinoHost.RunAsync(SubDChain.Of(caps, new ChainSeed.Boundary(bottomEdge)))),
            Assert.Single(await RhinoHost.RunAsync(SubDChain.Of(caps, new ChainSeed.Boundary(topEdge)))));
        using SubD bridged = await RhinoHost.RunAsync(bridge.Run(ModelGrid.Model, caps).Bind(static made => made.Only));

        Assert.True(bridged.IsValidWithLog(out string log), log);
        Assert.True(bridged.IsSolid);
        Assert.Equal((8, 12, 6), (bridged.Vertices.Count, bridged.Edges.Count, bridged.Faces.Count));
        SubDEdge[] connecting = [.. bridged.Edges.Where(static edge => edge.VertexFrom.ControlNetPoint.Z != edge.VertexTo.ControlNetPoint.Z)];
        Assert.Equal(4, connecting.Length);
        Assert.All(connecting, static edge => {
            Point3d from = edge.VertexFrom.ControlNetPoint;
            Point3d to = edge.VertexTo.ControlNetPoint;
            Assert.Equal((from.X, from.Y), (to.X, to.Y));
        });
        Assert.All(bridged.Edges, static edge => Assert.Equal(2, edge.FaceCount));
        Assert.Equal((8, 2, false), (caps.Edges.Count, caps.Faces.Count, caps.IsSolid));
    }

    private static bool AtHeight(SubDEdge edge, double z) => edge.VertexFrom.ControlNetPoint.Z == z && edge.VertexTo.ControlNetPoint.Z == z;

    private static SubD Caps(MeshFace top) {
        using Mesh mesh = new();
        mesh.Vertices.AddVertices([new Point3d(0, 0, 0), new Point3d(5, 0, 0), new Point3d(5, 3, 0), new Point3d(0, 3, 0),
            new Point3d(0, 0, 8), new Point3d(5, 0, 8), new Point3d(5, 3, 8), new Point3d(0, 3, 8)]);
        mesh.Faces.AddFace(3, 2, 1, 0);
        mesh.Faces.AddFace(top);
        mesh.Vertices.CullUnused();
        return SubD.CreateFromMesh(mesh);
    }
}
