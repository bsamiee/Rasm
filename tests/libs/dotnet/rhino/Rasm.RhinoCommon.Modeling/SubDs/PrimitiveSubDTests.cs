using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.SubDs;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.SubDs;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class PrimitiveSubDTests {
    [Theory]
    [InlineData(SubDEndCapStyle.Unset, SubDEdgeTag.Crease, SubDComponentLocation.Surface)]
    [InlineData((SubDEndCapStyle)byte.MaxValue, SubDEdgeTag.Crease, SubDComponentLocation.Surface)]
    [InlineData(SubDEndCapStyle.Quads, SubDEdgeTag.Unset, SubDComponentLocation.Surface)]
    [InlineData(SubDEndCapStyle.Quads, (SubDEdgeTag)byte.MaxValue, SubDComponentLocation.Surface)]
    [InlineData(SubDEndCapStyle.Quads, SubDEdgeTag.Crease, SubDComponentLocation.Unset)]
    [InlineData(SubDEndCapStyle.Quads, SubDEdgeTag.Crease, (SubDComponentLocation)byte.MaxValue)]
    public async Task AClosedCylinderRefusesUnspecifiedOrUnknownCapAndRadiusOptions(SubDEndCapStyle cap, SubDEdgeTag edges, SubDComponentLocation at) {
        PrimitiveSubD operation = new() { Cap = cap, CapEdges = edges, VertexLocation = at };
        _ = await Expect.FailReasonAsync(operation.Run(ModelGrid.Model, new Cylinder(new Circle(Plane.WorldXY, 4d), 7d)), RhinoReason.Invalid);
    }
}
