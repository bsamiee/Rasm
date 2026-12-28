using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Modeling.Booleans;
using Rasm.RhinoCommon.Modeling.Meshes;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Booleans;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MeshBooleanTests {
    [Theory]
    [InlineData(HostSetting.Enabled, HostSetting.Kept, false)]
    [InlineData(HostSetting.Kept, HostSetting.Enabled, true)]
    public async Task BooleansRefuseOverridesThatRequireTheSplitKernel(HostSetting coplanar, HostSetting ngons, bool split) {
        using Mesh solid = Mesh.CreateFromBox(new BoundingBox(0, 0, 0, 4, 3, 2), 1, 1, 1);
        using Mesh cutter = Mesh.CreateFromBox(new BoundingBox(1, -1, -1, 3, 4, 3), 1, 1, 1);
        MeshBoolean operation = new(split ? SetOperation.Split : SetOperation.Union) {
            Cutting = new MeshCutting { SplitAtCoplanar = coplanar, CreateNgons = ngons },
            ResolveSelfIntersections = split,
        };
        _ = await Expect.FailReasonAsync(operation.Run(ModelGrid.Model, new Operands<Mesh>([solid], Seq(cutter))), RhinoReason.Unsupported);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task AWallNoCutterReachesComesBackAsACopy(bool missed) {
        using Mesh wall = Mesh.CreateFromBox(new BoundingBox(0, 0, 0, 4, 3, 2), 1, 1, 1);
        using Mesh apart = Mesh.CreateFromBox(new BoundingBox(10, 0, 0, 14, 3, 2), 1, 1, 1);
        using Shapes<Mesh> made = await RhinoHost.RunAsync(
            new MeshBoolean(SetOperation.Difference).Run(ModelGrid.Model, new Operands<Mesh>([wall], Conversions.Present(missed, apart).ToSeq())));
        Mesh copy = Assert.Single(made.Values);
        Assert.NotSame(wall, copy);
        Assert.Equal(24d, Math.Abs(copy.Volume()), ModelGrid.Model.Absolute);
        Assert.Equal(Seq(0), Assert.Single(made.Sources));
    }
}
