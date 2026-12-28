using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Deformation;
using Rhino;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Deformation;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class SmoothingTests {
    [Fact]
    public async Task AnUnsetSmoothingFactorIsRefusedBeforeEditingTheCurve() {
        using PolylineCurve corner = new([Point3d.Origin, new(3, 0, 0), new(3, 2, 0)]);
        _ = await Expect.FailReasonAsync(new Smoothing(RhinoMath.UnsetValue).Curves.Run(corner), RhinoReason.OutOfRange);
    }
}
