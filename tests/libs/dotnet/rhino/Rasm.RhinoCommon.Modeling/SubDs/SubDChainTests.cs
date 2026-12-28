using Rasm.RhinoCommon.Modeling.SubDs;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.SubDs;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class SubDChainTests {
    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task ARequestedEdgeRunsBetweenItsLimitVerticesInSelectionOrder(bool reversed) {
        using Mesh mesh = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(0, 2), new Interval(0, 1), 2, 1);
        using SubD cage = SubD.CreateFromMesh(mesh);
        Assert.NotNull(cage);
        SubDEdge edge = cage.Edges.First(static link => link.FaceCount is 1);
        using NurbsCurve curve = await RhinoHost.RunAsync(new SubDChain([(edge.Id, reversed)], Closed: false).Rebound(cage).Bind(static chain => chain.Curve()));
        (SubDVertex start, SubDVertex end) = reversed ? (edge.VertexTo, edge.VertexFrom) : (edge.VertexFrom, edge.VertexTo);
        RhinoHost.PointsClose(start.SurfacePoint(), curve.PointAtStart, ModelGrid.Model.Absolute);
        RhinoHost.PointsClose(end.SurfacePoint(), curve.PointAtEnd, ModelGrid.Model.Absolute);
    }
}
