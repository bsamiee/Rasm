using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Solids;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Solids;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class BrepTopologyTests {
    [Fact]
    public async Task ATriangleClosesOverAReversedTrimAndAnEdgeWithoutItsVertexIsNamed() {
        using PlaneSurface surface = new(Plane.WorldXY, new Interval(0, 8), new Interval(0, 6));
        Point3d a = Point3d.Origin;
        Point3d b = new(8, 0, 0);
        Point3d c = new(2, 6, 0);
        using LineCurve baseline = new(a, new Point3d(10, 0, 0)) { Domain = new Interval(0, 10) };
        using LineCurve ab = new(a, b);
        using LineCurve cb = new(c, b);
        using LineCurve ca = new(c, a);
        using LineCurve bc = new(b, c);
        BrepTopology input = new([surface], [baseline, cb, ca], [(a, None), (b, None), (c, None)],
            [(0, 0, 1, Some(new Interval(0, 8)), None), (1, 2, 1, None, None), (2, 2, 0, None, None)], [
            new TopologyFace.Trimmed(0, Reversed: false,
                IterableNE.create((BrepLoopType.Outer, IterableNE.create<TopologyTrim>(
                    new TopologyTrim.Along(0, Rev3d: false, ab, None),
                    new TopologyTrim.Along(1, Rev3d: true, bc, None),
                    new TopologyTrim.Along(2, Rev3d: false, ca, None))))),
        ]);
        using Brep built = await RhinoHost.RunAsync(input.ToBrep());
        Assert.Equal(24d, built.GetArea(), 24d * ModelGrid.Model.Absolute);
        BrepTrim reversed = Assert.Single(built.Trims, static trim => trim.IsReversed());
        BrepEdge edge = Assert.IsType<BrepEdge>(reversed.Edge);
        Assert.Equal((1, c, b, b, c), (edge.EdgeIndex, edge.PointAtStart, edge.PointAtEnd, reversed.StartVertex.Location, reversed.EndVertex.Location));
        Fault<RhinoReason> fault = await Expect.FailReasonAsync((input with { Edges = [input.Edges[0], (1, 2, 5, None, None), input.Edges[2]] }).ToBrep(), RhinoReason.OutOfRange);
        Assert.Equal((Some(1), (ComponentIndexType.BrepVertex, 5, 3)), (fault.Index, Assert.IsType<(ComponentIndexType, int, int)>(fault.Subject)));
    }
}
