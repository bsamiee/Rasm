using Rasm.RhinoCommon.Modeling.Curves;
using Rasm.RhinoCommon.Modeling.Solids;
using Rasm.RhinoCommon.Modeling.Surfaces;
using Rhino;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Surfaces;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class LoftTests {
    [Theory]
    [InlineData(3.5, 2d, 9d)]
    [InlineData(1.25, 2d, 2.5)]
    public async Task ARefitSolidLoftStartedAwayFromRhinosThreadFacesOutAndEnclosesItsFrustum(double bottom, double top, double height) {
        Assert.False(RhinoApp.IsOnMainThread);
        using ArcCurve lower = new(new Circle(Plane.WorldXY, bottom));
        using ArcCurve upper = new(new Circle(new Plane(new Point3d(0, 0, height), Vector3d.ZAxis), top));
        Loft.Sections loft = new() { Type = LoftType.Straight, Solid = true, Fit = new CurveRebuild.Refit(ModelGrid.Model.Absolute) };
        using Brep solid = await RhinoHost.RunAsync(loft.Single(ModelGrid.Model, [lower, upper]));
        Assert.Equal(BrepSolidOrientation.Outward, solid.SolidOrientation);
        Assert.Equal(double.Pi * height * (bottom * bottom + bottom * top + top * top) / 3d, solid.GetVolume(), solid.GetArea() * ModelGrid.Model.Absolute);
    }

    [Fact]
    public async Task ACellKeepsItsStandingFacetsAndNamesTheOneThatCannotBeMade() {
        using LineCurve foot = new(Point3d.Origin, new Point3d(4, 0, 0));
        using LineCurve head = new(new Point3d(0, 3, 2), new Point3d(4, 3, 2));
        Point3d crown = new(2, 6, 5);
        using Batch<Shapes<Brep>> facets = await RhinoHost.RunAsync(new Loft.Ruled().Each(ModelGrid.Model, [[foot, head], [foot, head, foot], [head, crown]]));
        Assert.Equal(Seq(0, 2), facets.Made.Map(static row => row.Source));
        Assert.Equal(Seq(1), Assert.Single(facets.Refused).At);
        using Brep body = await RhinoHost.RunAsync(BrepCombination.Joined.Single(ModelGrid.Model, facets.Made.Map(static row => row.Made.Values[0])));
        Assert.Equal(4d * double.Hypot(3d, 2d) + 2d * double.Hypot(3d, 3d), body.GetArea(), 20d * ModelGrid.Model.Absolute);
        Assert.Equal(5, body.Edges.Count(static edge => edge.Valence is EdgeAdjacency.Naked));
    }
}
