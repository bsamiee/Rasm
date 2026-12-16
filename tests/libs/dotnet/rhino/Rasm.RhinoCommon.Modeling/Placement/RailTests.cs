using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Placement;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Placement;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class RailTests {
    [Fact]
    public void ATrimWithoutAnOwningFaceCannotSetTheRailFrame() {
        using Brep unfinished = new();
        using LineCurve guide = new(Point3d.Origin, new Point3d(10d, 0d, 0d));
        BrepLoop loop = unfinished.Loops.Add(BrepLoopType.Outer);
        BrepTrim trim = unfinished.Trims.Add(rev3d: false, loop, curve2dIndex: unfinished.AddTrimCurve(guide));
        Assert.Null(trim.Face);
        Rail rail = new(guide) { Alignment = new Alignment.Surface(trim) };

        Fault<RhinoReason> fault = Expect.FailedReason(new FrameArray.Along(rail, new Spacing.Count(2)).Stations(ModelGrid.Model), RhinoReason.Missing);

        Assert.Equal(trim.ComponentIndex(), Assert.IsType<ComponentIndex>(fault.Subject));
    }
}
