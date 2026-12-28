using Rasm.RhinoCommon.Modeling.Curves;
using Rasm.RhinoCommon.Modeling.Surfaces;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Surfaces;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class SurfaceEditTests {
    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task TheInteriorKnotNearestAParameterDisappearsFromTheRequestedAxisAlone(bool alongU) {
        double[] steps = [0d, 5d, 2d, 1d];
        using NurbsSurface surface = NurbsSurface.Create(dimension: 3, isRational: false, order0: 2, order1: 2, steps.Length, steps.Length);
        Assert.NotNull(surface);
        Assert.True(surface.KnotsU.CreateUniformKnots(1d));
        Assert.True(surface.KnotsV.CreateUniformKnots(2d));
        Assert.True(surface.SetDomain(1, new Interval(20d, 26d)));
        Assert.All(
            from u in Enumerable.Range(0, steps.Length)
            from v in Enumerable.Range(0, steps.Length)
            select (u, v),
            at => Assert.True(surface.Points.SetPoint(at.u, at.v, new Point3d(steps[at.u], steps[at.v], 0d))));
        SurfaceEdit.Knots removal = alongU ? new(SurfaceDirection.U, new KnotChange.RemoveNearest(0.4d)) : new(SurfaceDirection.V, new KnotChange.RemoveNearest(20.8d));
        using Surface result = await RhinoHost.RunAsync(removal.Run(ModelGrid.Model, surface));
        NurbsSurface edited = Assert.IsType<NurbsSurface>(result);
        Assert.Equal(alongU ? [0d, 2d, 3d] : [0d, 1d, 2d, 3d], edited.KnotsU);
        Assert.Equal(alongU ? [20d, 22d, 24d, 26d] : [20d, 24d, 26d], edited.KnotsV);
    }

    [Fact]
    public async Task ADividedSurfaceKeepsWhatLiesBelowTheParameterApartFromWhatLiesAbove() {
        using PlaneSurface sheet = new(Plane.WorldYZ, new Interval(-4, 8), new Interval(1, 6));
        using DividedSurface split = await RhinoHost.RunAsync(new SurfaceDivision.At(SurfaceDirection.U, -1d).Run(ModelGrid.Model, sheet));
        Assert.Equal(new Interval(-4, -1), Assert.Single(split.Values).Domain(0));
        Assert.Equal(new Interval(-1, 8), Assert.Single(split.Upper).Domain(0));
    }
}
