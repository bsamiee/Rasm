using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Solids;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Solids;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class BrepTopologyTests {

    // --- [TRIM_LOOPS]

    [Fact]
    public async Task ReversedEdgeTrimClosesTriangleWithoutChangingTheEdgeDirection() {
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
        Assert.True(built.IsValidWithLog(out string builtLog), builtLog);
        Assert.Equal(24d, built.GetArea(), 24d * ModelGrid.Model.Absolute);
        Assert.Equal(b, built.Edges[0].PointAtEnd);
        BrepTrim reversed = Assert.Single(built.Trims, static trim => trim.IsReversed());
        BrepEdge edge = Assert.IsType<BrepEdge>(reversed.Edge);
        Assert.Equal((1, c, b, b, c), (edge.EdgeIndex, edge.PointAtStart, edge.PointAtEnd, reversed.StartVertex.Location, reversed.EndVertex.Location));
    }

    [Theory]
    [InlineData(BrepTrimType.Singular, ComponentIndexType.BrepVertex)]
    [InlineData(BrepTrimType.Boundary, ComponentIndexType.BrepEdge)]
    public async Task AnAbsentTrimReferenceReportsTheOwningFace(BrepTrimType kind, ComponentIndexType component) {
        using PlaneSurface surface = new(Plane.WorldXY, new Interval(0, 8), new Interval(0, 6));
        using PolylineCurve boundary = new(new Rectangle3d(Plane.WorldXY, 8, 6).ToPolyline());
        using LineCurve curve = new(Point3d.Origin, new Point3d(8, 0, 0));
        TopologyTrim reference = kind is BrepTrimType.Singular
            ? new TopologyTrim.Singular(5, curve, IsoStatus.South)
            : new TopologyTrim.Along(5, Rev3d: false, curve, None);
        BrepTopology input = new([surface], [], [], [], [
            new TopologyFace.Planar(0, IterableNE.create((BrepLoopType.Outer, IterableNE.create<Curve>(boundary)))),
            new TopologyFace.Trimmed(0, Reversed: false, IterableNE.create((BrepLoopType.Outer, IterableNE.create(reference)))),
        ]);
        Fault<RhinoReason> fault = (await input.ToBrep().RequireFailureAsync()).Single<Fault<RhinoReason>>();
        Assert.Equal((Some(RhinoReason.OutOfRange), Some(1)), (fault.Reason, fault.Index));
        Assert.Equal((component, 5, 0), Assert.IsType<(ComponentIndexType, int, int)>(fault.Subject));
    }

    [Fact]
    public async Task ALoopThatNeverReturnsToItsFirstVertexIsInvalidTopology() {
        using PlaneSurface surface = new(Plane.WorldXY, new Interval(0, 8), new Interval(0, 6));
        using LineCurve curve = new(Point3d.Origin, new Point3d(8, 0, 0));
        BrepTopology input = new([surface], [curve], [(Point3d.Origin, None), (new Point3d(8, 0, 0), None)], [(0, 0, 1, None, None)], [
            new TopologyFace.Trimmed(0, Reversed: false,
                IterableNE.create((BrepLoopType.Outer, IterableNE.create<TopologyTrim>(new TopologyTrim.Along(0, Rev3d: false, curve, Some(IsoStatus.South)))))),
        ]);
        Assert.Equal(Some(RhinoReason.Invalid), (await input.ToBrep().RequireFailureAsync()).Single<Fault<RhinoReason>>().Reason);
    }

    // --- [EDGES]

    [Theory]
    [InlineData(-1d, 1d)]
    [InlineData(0d, 2d)]
    [InlineData(0d, double.PositiveInfinity)]
    [InlineData(1d, 0d)]
    public async Task AnEdgeRequiresAnIncreasingSubdomainOfItsCurve(double start, double end) {
        using LineCurve curve = new(Point3d.Origin, new Point3d(1, 0, 0)) { Domain = new Interval(0, 1) };
        BrepTopology input = new([], [curve], [(Point3d.Origin, None), (new Point3d(1, 0, 0), None)],
            [(0, 0, 1, Some(new Interval(start, end)), None)], []);
        Fault<RhinoReason> fault = await Expect.FailReasonAsync(input.ToBrep(), RhinoReason.OutOfRange);
        Assert.Equal(Some(0), fault.Index);
        Assert.Equal(input.Edges[0], fault.Subject);
    }

    [Theory]
    [InlineData(-1)]
    [InlineData(2)]
    [InlineData(5)]
    public async Task EdgeNamingAnAbsentVertexFailsAsOutOfRangeAtItsIndex(int vertex) {
        using LineCurve curve = new(Point3d.Origin, new Point3d(1, 0, 0));
        BrepTopology input = new([], [curve], [(Point3d.Origin, None), (new Point3d(1, 0, 0), None)], [(0, 0, 1, None, None), (0, 0, vertex, None, None)], []);
        Fault<RhinoReason> fault = (await input.ToBrep().RequireFailureAsync()).Single<Fault<RhinoReason>>();
        Assert.Equal((Some(RhinoReason.OutOfRange), Some(1)), (fault.Reason, fault.Index));
        Assert.Equal((ComponentIndexType.BrepVertex, vertex, 2), Assert.IsType<(ComponentIndexType, int, int)>(fault.Subject));
    }
}
