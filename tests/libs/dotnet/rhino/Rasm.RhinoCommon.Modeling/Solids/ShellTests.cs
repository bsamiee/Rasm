using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Solids;
using Xunit;
using Xunit.Sdk;

namespace Rasm.RhinoCommon.Modeling.Tests.Solids;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class ShellTests {

    // --- [HOLLOWING]

    [Fact]
    public async Task HollowingReportsWhichRequestedOpeningIsOutsideTheFaceTable() {
        using Brep box = new Box(new BoundingBox(0, 0, 0, 30, 20, 10)).ToBrep() ?? throw NotNullException.ForNullValue();
        Assert.NotNull(box);
        Fault<RhinoReason> failure = await Expect.FailReasonAsync(new Shell.Hollow([0, box.Faces.Count], 1d).Run(ModelGrid.Model, box), RhinoReason.OutOfRange);
        Assert.Equal(Some(1), failure.Index);
    }

    // --- [OFFSETTING]

    [Fact]
    public Task SignedSolidOffsetOfAPlaneEnclosesTheSlabBetweenTheTwoPlanes()
        => Gen.Int[1, 5].Select(Gen.Bool).SampleAsync(static async (thickness, upwards) => {
            double distance = upwards ? thickness : -thickness;
            using PlaneSurface surface = new(Plane.WorldXY, new Interval(0, 13), new Interval(0, 7));
            using Brep sheet = surface.ToBrep();
            using ShellShapes offset = await RhinoHost.RunAsync(new Shell.Offset(distance) { Solid = true }.Run(ModelGrid.Model, sheet));
            Brep slab = Assert.Single(offset.Values);
            Assert.Equal(BrepSolidOrientation.Outward, slab.SolidOrientation);
            Assert.Equal(13d * 7d * thickness, slab.GetVolume(), slab.GetArea() * ModelGrid.Model.Absolute);
            BoundingBox bounds = slab.GetBoundingBox(accurate: true);
            Assert.Equal(Math.Min(0d, distance), bounds.Min.Z, ModelGrid.Model.Absolute);
            Assert.Equal(Math.Max(0d, distance), bounds.Max.Z, ModelGrid.Model.Absolute);
        }, iter: 12);
}
