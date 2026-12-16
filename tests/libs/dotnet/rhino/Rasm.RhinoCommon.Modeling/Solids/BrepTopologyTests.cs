using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Solids;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Solids;

public sealed class BrepTopologyTests {
    [Fact]
    public async Task DeclaredTriangularFaceUsesItsSingularCornerAndHasAnalyticArea() {
        Point3d corner = new(2, 6, 0);
        using Brep? created = Brep.CreateFromCornerPoints(Point3d.Origin, new Point3d(8, 0, 0), corner, corner, ModelGrid.Model.Absolute);
        Brep reference = Assert.IsType<Brep>(created);
        BrepTopology topology = DeclaredTriangle(reference);
        BrepTrim singular = Assert.Single(reference.Trims, static trim => trim.TrimType is BrepTrimType.Singular);
        using Brep built = await RhinoHost.RunAsync(topology.ToBrep());
        Assert.True(built.IsValidWithLog(out string builtLog), builtLog);
        Assert.Equal((1, 3, 3, 4), (built.Faces.Count, built.Edges.Count, built.Vertices.Count, built.Trims.Count));
        BrepTrim collapsed = Assert.Single(built.Trims, static trim => trim.TrimType is BrepTrimType.Singular);
        Assert.Equal(singular.IsoStatus, collapsed.IsoStatus);
        Assert.InRange(collapsed.StartVertex.Location.DistanceTo(singular.StartVertex.Location), 0d, ModelGrid.Model.Absolute);
        Assert.Equal(reference.Trims.Select(static trim => trim.IsReversed()), built.Trims.Select(static trim => trim.IsReversed()));
        Assert.Equal(24d, built.GetArea(), 24d * ModelGrid.Model.Absolute);
    }

    [Fact]
    public async Task ReversedEdgeTrimClosesTriangleWithoutChangingTheEdgeDirection() {
        using PlaneSurface surface = new(Plane.WorldXY, new Interval(0, 8), new Interval(0, 6));
        Point3d a = Point3d.Origin;
        Point3d b = new(8, 0, 0);
        Point3d c = new(2, 6, 0);
        using LineCurve ab = new(a, b);
        using LineCurve cb = new(c, b);
        using LineCurve ca = new(c, a);
        using LineCurve bc = new(b, c);
        BrepTopology input = new([surface], [ab, cb, ca], [(a, None), (b, None), (c, None)], [(0, 0, 1, None, None), (1, 2, 1, None, None), (2, 2, 0, None, None)], [
            new TopologyFace.Trimmed(0, Reversed: false,
                IterableNE.create((BrepLoopType.Outer, IterableNE.create<TopologyTrim>(
                    new TopologyTrim.Along(0, Rev3d: false, ab, None),
                    new TopologyTrim.Along(1, Rev3d: true, bc, None),
                    new TopologyTrim.Along(2, Rev3d: false, ca, None))))),
        ]);
        using Brep built = await RhinoHost.RunAsync(input.ToBrep());
        Assert.True(built.IsValidWithLog(out string builtLog), builtLog);
        Assert.Equal(24d, built.GetArea(), 24d * ModelGrid.Model.Absolute);
        BrepTrim reversed = Assert.Single(built.Trims, static trim => trim.IsReversed());
        Assert.Equal((1, c, b, b, c), (reversed.Edge.EdgeIndex, reversed.Edge.PointAtStart, reversed.Edge.PointAtEnd, reversed.StartVertex.Location, reversed.EndVertex.Location));
    }

    [Fact]
    public async Task TrimReferencingAnAbsentEdgeIsRefusedAtItsFaceIndex() {
        using PlaneSurface surface = new(Plane.WorldXY, new Interval(0, 8), new Interval(0, 6));
        using LineCurve trim = new(Point3d.Origin, new Point3d(8, 0, 0));
        BrepTopology input = new([surface], [], [], [], [
            new TopologyFace.Trimmed(0, Reversed: false,
                IterableNE.create((BrepLoopType.Outer, IterableNE.create<TopologyTrim>(new TopologyTrim.Along(0, Rev3d: false, trim, None))))),
        ]);
        Fault<RhinoReason> fault = (await input.ToBrep().RequireFailureAsync()).Single<Fault<RhinoReason>>();
        Assert.Equal((Some(RhinoReason.OutOfRange), Some(0)), (fault.Reason, fault.Index));
    }

    [Fact]
    public async Task SingularTrimReferencingAnAbsentVertexIsRefused() {
        using PlaneSurface surface = new(Plane.WorldXY, new Interval(0, 8), new Interval(0, 6));
        using LineCurve trim = new(new Point3d(0, 0, 0), new Point3d(8, 0, 0));
        BrepTopology input = new([surface], [], [], [], [
            new TopologyFace.Trimmed(0, Reversed: false,
                IterableNE.create((BrepLoopType.Outer, IterableNE.create<TopologyTrim>(new TopologyTrim.Singular(0, trim, IsoStatus.South))))),
        ]);
        Fault<RhinoReason> fault = (await input.ToBrep().RequireFailureAsync()).Single<Fault<RhinoReason>>();
        Assert.Equal((Some(RhinoReason.OutOfRange), Some(0)), (fault.Reason, fault.Index));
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

    [Fact]
    public async Task EdgeNamingAnAbsentVertexFailsAsOutOfRangeAtItsIndex() {
        using LineCurve curve = new(Point3d.Origin, new Point3d(1, 0, 0));
        BrepTopology input = new([], [curve], [(Point3d.Origin, None), (new Point3d(1, 0, 0), None)], [(0, 0, 5, None, None)], []);
        Fault<RhinoReason> fault = (await input.ToBrep().RequireFailureAsync()).Single<Fault<RhinoReason>>();
        Assert.Equal((Some(RhinoReason.OutOfRange), Some(0)), (fault.Reason, fault.Index));
    }

    private static BrepTopology DeclaredTriangle(Brep reference)
        => new(
            toSeq(reference.Surfaces),
            toSeq(reference.Curves3D),
            toSeq(reference.Vertices).Map(static vertex => (vertex.Location, Some(vertex.Tolerance))),
            toSeq(reference.Edges).Map(static edge => (edge.EdgeCurveIndex, edge.StartVertex.VertexIndex, edge.EndVertex.VertexIndex, Some(edge.Domain), Some(edge.Tolerance))),
            [new TopologyFace.Trimmed(0, Reversed: false, IterableNE.create((BrepLoopType.Outer,
                IterableNE.create(Trim(reference, reference.Trims[0]), reference.Trims.Skip(1).Select(trim => Trim(reference, trim))))))]);

    private static TopologyTrim Trim(Brep reference, BrepTrim trim)
        => trim.TrimType is BrepTrimType.Singular
            ? new TopologyTrim.Singular(trim.StartVertex.VertexIndex, reference.Curves2D[trim.TrimCurveIndex], trim.IsoStatus)
            : new TopologyTrim.Along(trim.Edge.EdgeIndex, trim.IsReversed(), reference.Curves2D[trim.TrimCurveIndex], Some(trim.IsoStatus));
}
