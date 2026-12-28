using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Meshes;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Meshes;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MeshPatchTests {
    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task AnOpenRingIsIndexedWithinItsOwnSetOfOutlinesOrHoles(bool hole) {
        using PolylineCurve outline = new([new Point3d(0, 0, 0), new Point3d(6, 0, 0), new Point3d(6, 4, 0), new Point3d(0, 4, 0), new Point3d(0, 0, 0)]);
        using PolylineCurve closed = new([new Point3d(1, 1, 0), new Point3d(2, 1, 0), new Point3d(2, 2, 0), new Point3d(1, 1, 0)]);
        using PolylineCurve open = new([new Point3d(3, 1, 0), new Point3d(4, 1, 0), new Point3d(4, 2, 0)]);
        MeshPatch.Filled patch = new() { Holes = hole ? [closed, open] : [] };
        Fault<RhinoReason> fault = await Expect.FailReasonAsync(patch.Run(ModelGrid.Model, hole ? [outline] : [outline, open]), RhinoReason.Invalid);
        Assert.Equal(Some(1), fault.Index);
    }
}
