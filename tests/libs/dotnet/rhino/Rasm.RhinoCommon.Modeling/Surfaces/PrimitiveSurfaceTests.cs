using Rasm.RhinoCommon.Modeling.Surfaces;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Surfaces;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class PrimitiveSurfaceTests {
    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task ABoxGivesSixSidesThatFaceOut(bool nurbs) {
        Box box = new(Plane.WorldXY, new Interval(1d, 7d), new Interval(-2d, 3d), new Interval(4d, 9d));
        using Shapes<Surface> sides = await RhinoHost.RunAsync(new PrimitiveSurface { Nurbs = nurbs }.Run(ModelGrid.Model, box));
        Assert.Equal(6, sides.Values.Count);
        Assert.All(sides.Values, side => {
            (double u, double v) = (side.Domain(0).Mid, side.Domain(1).Mid);
            Assert.True(side.NormalAt(u, v) * (side.PointAt(u, v) - box.Center) > 0d);
        });
    }
}
