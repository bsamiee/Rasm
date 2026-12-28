using Rasm.RhinoCommon.Modeling.Surroundings;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Surroundings;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ContactLinesTests {
    [Fact]
    public async Task AWallSunkIntoAMirroredSlabMeetsItAroundTheWallsFoot() {
        using Mesh wall = Mesh.CreateFromBox(new BoundingBox(0, 0, -0.5, 10, 1, 4), 1, 1, 1);
        using Mesh slab = Mesh.CreateFromBox(new BoundingBox(-15, -5, -1, 5, 6, 0), 1, 1, 1);
        Transform mirror = Transform.Mirror(Point3d.Origin, Vector3d.XAxis);
        using Shapes<Curve> contact = await RhinoHost.RunAsync(new ContactLines().Run(ModelGrid.Model,
            ([new PlacedMesh([wall], Transform.Identity)], [new PlacedMesh([slab], mirror)])));
        Assert.Equal(22d, contact.Values.Sum(static curve => curve.GetLength()), ModelGrid.Model.Absolute);
        Assert.All(contact.Values, static curve => Assert.Equal(0d, curve.GetBoundingBox(accurate: true).Max.Z, ModelGrid.Model.Absolute));
        Assert.All(contact.Sources, static source => Assert.Equal(Seq(0), source));
    }
}
