using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.SubDs;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.SubDs;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class SubDFormTests {

    // --- [SPHERES]

    [Theory]
    [InlineData(SubDComponentLocation.Unset)]
    [InlineData((SubDComponentLocation)byte.MaxValue)]
    public async Task ASphereRequiresAControlNetOrLimitSurfaceRadius(SubDComponentLocation at) {
        SubDForm.Spherical sphere = new(4d, new SphereTiling.Quad(1)) { At = at };
        _ = await Expect.FailReasonAsync(sphere.Run(ModelGrid.Model, Plane.WorldXY), RhinoReason.Invalid);
    }

    // --- [CYLINDERS]

    [Theory]
    [InlineData(SubDEndCapStyle.Unset, SubDEdgeTag.Crease, SubDComponentLocation.Surface)]
    [InlineData((SubDEndCapStyle)byte.MaxValue, SubDEdgeTag.Crease, SubDComponentLocation.Surface)]
    [InlineData(SubDEndCapStyle.Quads, SubDEdgeTag.Unset, SubDComponentLocation.Surface)]
    [InlineData(SubDEndCapStyle.Quads, (SubDEdgeTag)byte.MaxValue, SubDComponentLocation.Surface)]
    [InlineData(SubDEndCapStyle.Quads, SubDEdgeTag.Crease, SubDComponentLocation.Unset)]
    [InlineData(SubDEndCapStyle.Quads, SubDEdgeTag.Crease, (SubDComponentLocation)byte.MaxValue)]
    public async Task AClosedCylinderRefusesUnspecifiedOrUnknownCapAndRadiusOptions(
        SubDEndCapStyle cap, SubDEdgeTag edges, SubDComponentLocation radiusAt) {
        SubDForm.Cylindrical cylinder = new(4d, new Interval(0, 7), 8, 2) {
            Cap = cap, CapEdges = edges, RadiusAt = radiusAt,
        };
        _ = await Expect.FailReasonAsync(cylinder.Run(ModelGrid.Model, Plane.WorldXY), RhinoReason.Invalid);
    }
}
