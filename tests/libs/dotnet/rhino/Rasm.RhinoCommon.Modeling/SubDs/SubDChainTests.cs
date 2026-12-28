using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.SubDs;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.SubDs;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class SubDChainTests {
    [Fact]
    public Task MissingBoundaryEdgesKeepTheirUnsignedIdsInTheRefusal()
        => Gen.UInt[int.MaxValue + 1u, uint.MaxValue].SampleAsync(static async id => {
            using Mesh mesh = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(0, 2), new Interval(0, 1), 2, 1);
            using SubD cage = SubD.CreateFromMesh(mesh);
            Assert.NotNull(cage);
            Fault<RhinoReason> fault = await Expect.FailReasonAsync(SubDChain.Boundary(cage, id), RhinoReason.OutOfRange);
            Assert.Equal((ComponentIndexType.SubdEdge, id), Assert.IsType<(ComponentIndexType, uint)>(fault.Subject));
        }, iter: 12, threads: 1);

    [Fact]
    public async Task AnInteriorEdgeCannotSeedANearbyBoundary() {
        using Mesh mesh = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(0, 2), new Interval(0, 1), 2, 1);
        using SubD cage = SubD.CreateFromMesh(mesh);
        Assert.NotNull(cage);
        uint id = Assert.Single(cage.Edges, static edge => edge.FaceCount is 2).Id;
        Fault<RhinoReason> fault = await Expect.FailReasonAsync(SubDChain.Boundary(cage, id), RhinoReason.Missing);
        Assert.Equal((ComponentIndexType.SubdEdge, id), Assert.IsType<(ComponentIndexType, uint)>(fault.Subject));
    }

    [Theory]
    [InlineData(ChainDirection.Unset, SubDChainType.MixedTag)]
    [InlineData(ChainDirection.Both, SubDChainType.Unset)]
    public async Task GrowingAChainRequiresADirectionAndAnEdgeRule(ChainDirection direction, SubDChainType rule) {
        using Mesh mesh = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(0, 2), new Interval(0, 1), 2, 1);
        using SubD cage = SubD.CreateFromMesh(mesh);
        Assert.NotNull(cage);
        _ = await Expect.FailReasonAsync(SubDChain.Grown(cage, cage.Edges.First().Id, direction, rule), RhinoReason.Invalid);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task ARequestedEdgeRunsBetweenItsLimitVerticesInSelectionOrder(bool reversed) {
        using Mesh mesh = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(0, 2), new Interval(0, 1), 2, 1);
        using SubD cage = SubD.CreateFromMesh(mesh);
        Assert.NotNull(cage);
        SubDEdge edge = cage.Edges.First(static link => link.FaceCount is 1);
        using NurbsCurve curve = await RhinoHost.RunAsync(new SubDChain([(edge.Id, reversed)], Closed: false).Rebound(cage).Bind(static chain => chain.Curve()));
        RhinoHost.PointsClose((reversed ? edge.VertexTo : edge.VertexFrom).SurfacePoint(), curve.PointAtStart, ModelGrid.Model.Absolute);
        RhinoHost.PointsClose((reversed ? edge.VertexFrom : edge.VertexTo).SurfacePoint(), curve.PointAtEnd, ModelGrid.Model.Absolute);
    }
}
