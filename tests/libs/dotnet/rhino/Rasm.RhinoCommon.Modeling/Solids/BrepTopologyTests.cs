using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Solids;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Solids;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class BrepTopologyTests {

    [Fact]
    public async Task PlanarFaceAssemblesIntoAValidBrep() {
        using PlaneSurface surface = new(Plane.WorldXY, new Interval(0, 10), new Interval(0, 10));
        using PolylineCurve boundary = new([new Point3d(0, 0, 0), new Point3d(10, 0, 0), new Point3d(10, 10, 0), new Point3d(0, 10, 0), new Point3d(0, 0, 0)]);
        using Brep built = await RhinoHost.RunAsync(
            new BrepTopology([surface], [], [], [], [new TopologyFace.Planar(0, IterableNE.create((BrepLoopType.Outer, IterableNE.create<Curve>(boundary))))]).ToBrep());
        Assert.True(built.IsValidTopology(out string topology), topology);
        Assert.True(built.IsValidGeometry(out string geometry), geometry);
        Assert.Equal((1, 4), (built.Faces.Count, built.Edges.Count));
        Assert.Equal(100d, built.GetArea(), 100d * ModelGrid.Model.Absolute);
    }

    [Fact]
    public async Task EdgeNamingAnAbsentVertexFailsAsOutOfRangeAtItsIndex() {
        using LineCurve curve = new(Point3d.Origin, new Point3d(1, 0, 0));
        BrepTopology input = new([], [curve], [(Point3d.Origin, None), (new Point3d(1, 0, 0), None)], [(0, 0, 5, None, None)], []);
        Fault<RhinoReason> fault = (await input.ToBrep().RequireFailureAsync()).Single<Fault<RhinoReason>>();
        Assert.Equal((Some(RhinoReason.OutOfRange), Some(0)), (fault.Reason, fault.Index));
    }
}
