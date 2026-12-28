using Rasm.RhinoCommon.Modeling.Curves;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Curves;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class EdgeCurvesTests {
    [Fact]
    public async Task SubDEdgesFollowTheLimitSurfaceUnderTheirOriginalIdsBeforeRedraw() {
        using Mesh cage = Mesh.CreateFromBox(new BoundingBox(0, 0, 0, 4, 3, 2), 2, 2, 1);
        using SubD source = SubD.CreateFromMesh(cage);
        source.ClearEvaluationCache();
        using Shapes<Curve> curves = await RhinoHost.RunAsync(new EdgeCurves().Run(ModelGrid.Model, source));
        _ = source.UpdateSurfaceMeshCache(lazyUpdate: false);
        using Shapes<Curve> limit = new([.. source.DuplicateEdgeCurves()]);
        Assert.Equal(source.Edges.Select(static edge => edge.ComponentIndex().Index).Order(), curves.Sources.Select(static row => Assert.Single(row)).Order());
        Assert.All(curves.Values, (curve, index) => {
            int id = Assert.Single(curves.Sources[index]);
            SubDEdge edge = Assert.Single(source.Edges, edge => edge.ComponentIndex().Index == id);
            Point3d[] ends = [edge.VertexFrom.SurfacePoint(), edge.VertexTo.SurfacePoint()];
            Assert.All(ends, end => RhinoHost.PointsClose(end, new[] { curve.PointAtStart, curve.PointAtEnd }.MinBy(end.DistanceTo), ModelGrid.Model.Absolute));
            Point3d middle = curve.PointAtNormalizedLength(0.5d);
            RhinoHost.PointsClose(middle, limit.Values.Map(static held => held.PointAtNormalizedLength(0.5d)).MinBy(middle.DistanceTo), ModelGrid.Model.Absolute);
        });
    }
}
