using Rasm.RhinoCommon.Modeling.Analysis;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Analysis;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class TopologyGraphTests {
    [Fact]
    public async Task EndpointJointsUseTransitiveClustersInFirstEncounterOrder() {
        double tolerance = ModelGrid.Model.Absolute;
        using LineCurve first = new(Point3d.Origin, new Point3d(0d, 10d * tolerance, 0d));
        using LineCurve separate = new(new Point3d(2d * tolerance, 0d, 0d), new Point3d(0d, 20d * tolerance, 0d));
        using LineCurve beyondFirst = new(new Point3d(1.5d * tolerance, 0d, 0d), new Point3d(0d, 30d * tolerance, 0d));
        using LineCurve bridge = new(new Point3d(0.75d * tolerance, 0d, 0d), new Point3d(0d, 40d * tolerance, 0d));
        TopologyGraph graph = await RhinoHost.RunAsync(TopologyGraph.Of(ModelGrid.Model, Seq<GeometryBase>(first, separate, beyondFirst, bridge)));
        Assert.Equal([0, 1, 2, 3, 4], graph.Graph.Vertices);
        Assert.Equal([(0, 1, 0), (0, 2, 1), (0, 3, 2), (0, 4, 3)], graph.Graph.Edges.OrderBy(static edge => edge.Tag).Select(static edge => (edge.Source, edge.Target, edge.Tag)));
    }
}
