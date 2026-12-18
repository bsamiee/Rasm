using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Booleans;
using Rasm.RhinoCommon.Modeling.Meshes;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Booleans;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MeshBooleanTests {
    [Fact]
    public async Task MeshUnionRefusesSplitOnlyCoplanarSettings() {
        using Mesh solid = Mesh.CreateFromBox(new BoundingBox(0, 0, 0, 4, 3, 2), 1, 1, 1);
        MeshBoolean union = new(SetOperation.Union) { Cutting = new MeshCutting { SplitAtCoplanar = HostSetting.Enabled } };
        _ = await Expect.FailReasonAsync(union.Run(ModelGrid.Model, new Operands<Mesh>([solid])), RhinoReason.Unsupported);
    }
}
