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

    // --- [LIMIT_CURVES]

    [Fact]
    public async Task AReversedEdgeRequestRunsTheLimitCurveTheOtherWay() {
        using Mesh mesh = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(0, 2), new Interval(0, 1), 2, 1);
        using SubD cage = SubD.CreateFromMesh(mesh);
        Assert.NotNull(cage);
        uint id = cage.Edges.First(static edge => edge.FaceCount is 1).Id;
        (Option<NurbsCurve> ahead, Option<NurbsCurve> aheadLoft) = await RhinoHost.RunAsync(new SubDChain([(id, false)], Closed: false).Curves(cage));
        (Option<NurbsCurve> back, Option<NurbsCurve> backLoft) = await RhinoHost.RunAsync(new SubDChain([(id, true)], Closed: false).Curves(cage));
        (aheadLoft.ToSeq() + backLoft.ToSeq()).Iter(static loft => loft.Dispose());
        using NurbsCurve forward = Assert.Single(ahead.ToSeq());
        using NurbsCurve reversed = Assert.Single(back.ToSeq());
        Assert.True(forward.PointAtStart.DistanceTo(forward.PointAtEnd) > ModelGrid.Model.Absolute);
        RhinoHost.PointsClose(forward.PointAtStart, reversed.PointAtEnd, ModelGrid.Model.Absolute);
        RhinoHost.PointsClose(forward.PointAtEnd, reversed.PointAtStart, ModelGrid.Model.Absolute);
    }
}
