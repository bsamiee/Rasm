using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.SubDs;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.SubDs;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class SubDChainTests {

    // --- [BOUNDARIES]

    [Fact]
    public Task MissingBoundaryEdgesKeepTheirUnsignedIdsInTheRefusal()
        => Gen.UInt[int.MaxValue + 1u, uint.MaxValue].SampleAsync(static async id => {
            using Mesh mesh = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(0, 2), new Interval(0, 1), 2, 1);
            using SubD cage = SubD.CreateFromMesh(mesh);
            Assert.NotNull(cage);
            Fault<RhinoReason> fault = await Expect.FailReasonAsync(SubDChain.Of(cage, new ChainSeed.Boundary(id)), RhinoReason.OutOfRange);
            Assert.Equal((ComponentIndexType.SubdEdge, id), Assert.IsType<(ComponentIndexType, uint)>(fault.Subject));
        }, iter: 12, threads: 1);

    [Fact]
    public async Task AnInteriorEdgeCannotSeedANearbyBoundary() {
        using Mesh mesh = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(0, 2), new Interval(0, 1), 2, 1);
        using SubD cage = SubD.CreateFromMesh(mesh);
        Assert.NotNull(cage);
        uint id = Assert.Single(cage.Edges, static edge => edge.FaceCount is 2).Id;
        Fault<RhinoReason> fault = await Expect.FailReasonAsync(SubDChain.Of(cage, new ChainSeed.Boundary(id)), RhinoReason.Missing);
        Assert.Equal((ComponentIndexType.SubdEdge, id), Assert.IsType<(ComponentIndexType, uint)>(fault.Subject));
    }

    // --- [GROWTH]

    [Theory]
    [InlineData(ChainDirection.Unset, SubDChainType.MixedTag)]
    [InlineData(ChainDirection.Both, SubDChainType.Unset)]
    public async Task GrowingAChainRequiresADirectionAndAnEdgeRule(ChainDirection direction, SubDChainType rule) {
        using Mesh mesh = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(0, 2), new Interval(0, 1), 2, 1);
        using SubD cage = SubD.CreateFromMesh(mesh);
        Assert.NotNull(cage);
        ChainSeed.Grown seed = new(cage.Edges.First().Id, direction, rule);
        _ = await Expect.FailReasonAsync(SubDChain.Of(cage, seed), RhinoReason.Invalid);
    }
}
