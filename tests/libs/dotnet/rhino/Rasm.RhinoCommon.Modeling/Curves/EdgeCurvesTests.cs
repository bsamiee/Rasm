using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Curves;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Curves;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class EdgeCurvesTests {
    [Theory]
    [InlineData((EdgeAdjacency)(-1))]
    [InlineData((EdgeAdjacency)int.MaxValue)]
    public async Task AnUnknownValenceCannotBeReportedAsAnEmptyEdgeSelection(EdgeAdjacency valence) {
        using Mesh sheet = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(0, 4), new Interval(0, 3), 1, 1);
        _ = await Expect.FailReasonAsync(new EdgeCurves(new EdgeFilter.Valence(valence)).Run(ModelGrid.Model, sheet), RhinoReason.Unsupported);
    }

    [Fact]
    public async Task AClosedSubDHasNoNakedEdgesAndLeavesItsColdSurfaceMeshCacheUntouched() {
        using Mesh cage = Mesh.CreateFromBox(new BoundingBox(0, 0, 0, 4, 3, 2), 2, 2, 1);
        using SubD source = SubD.CreateFromMesh(cage);
        Assert.NotNull(source);
        source.ClearEvaluationCache();
        using Shapes<Curve> curves = await RhinoHost.RunAsync(new EdgeCurves(new EdgeFilter.Valence(EdgeAdjacency.Naked)).Run(ModelGrid.Model, source));
        Assert.Empty(curves.Values);
        Assert.False(source.SurfaceMeshCacheExists(bTextureCoordinatesExist: false, bCurvaturesExist: false, bColorsExist: false));
    }

    [Fact]
    public async Task SubDEdgesFollowTheLimitSurfaceUnderTheirOriginalIdsBeforeRedraw() {
        using Mesh cage = Mesh.CreateFromBox(new BoundingBox(0, 0, 0, 4, 3, 2), 2, 2, 1);
        using SubD? builtSource = SubD.CreateFromMesh(cage);
        SubD source = Assert.IsType<SubD>(builtSource, exactMatch: false);
        source.ClearEvaluationCache();
        using Shapes<Curve> curves = await RhinoHost.RunAsync(new EdgeCurves(new EdgeFilter.All()).Run(ModelGrid.Model, source));
        _ = source.UpdateSurfaceMeshCache(lazyUpdate: false);
        using Shapes<Curve> limit = new([.. source.DuplicateEdgeCurves()]);
        Assert.Equal(source.Edges.Select(static edge => edge.ComponentIndex().Index).Order(), curves.Sources.Select(static row => Assert.Single(row)).Order());
        Assert.All(curves.Values, (curve, index) => {
            int id = Assert.Single(curves.Sources[index]);
            SubDEdge edge = Assert.Single(source.Edges, edge => edge.ComponentIndex().Index == id);
            Point3d start = edge.VertexFrom.SurfacePoint();
            Point3d end = edge.VertexTo.SurfacePoint();
            double tolerance = ModelGrid.Model.Absolute;
            bool reversed = curve.PointAtStart.DistanceTo(end) < curve.PointAtStart.DistanceTo(start);
            RhinoHost.PointsClose(reversed ? end : start, curve.PointAtStart, tolerance);
            RhinoHost.PointsClose(reversed ? start : end, curve.PointAtEnd, tolerance);
            Curve expected = Assert.Single(limit.Values, candidate =>
                (candidate.PointAtStart.DistanceTo(start) <= tolerance && candidate.PointAtEnd.DistanceTo(end) <= tolerance)
                || (candidate.PointAtStart.DistanceTo(end) <= tolerance && candidate.PointAtEnd.DistanceTo(start) <= tolerance));
            RhinoHost.PointsClose(expected.PointAtNormalizedLength(0.5d), curve.PointAtNormalizedLength(0.5d), tolerance);
        });
    }
}
