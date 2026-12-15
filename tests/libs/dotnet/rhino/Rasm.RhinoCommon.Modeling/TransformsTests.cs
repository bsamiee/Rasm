using CsCheck;
using Rhino;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class TransformsTests {

    // --- [ORIENTATION]

    [Fact]
    public Task MirroredSolidStaysOutwardWithItsVolume()
        => s_mirror.SampleAsync(static async mirror => {
            using Brep box = new Box(new BoundingBox(0, 0, 0, 10, 10, 10)).ToBrep();
            using Brep mirrored = await RhinoHost.RunAsync(Edits.Transformed(box, mirror));
            Assert.Equal(BrepSolidOrientation.Outward, mirrored.SolidOrientation);
            Assert.Equal(1000d, mirrored.GetVolume(), box.GetArea() * ModelGrid.Model.Absolute);
        });

    [Fact]
    public Task MirroredMeshStaysOutwardWithEveryFacePointingAway()
        => s_mirror.SampleAsync(static async mirror => {
            using Mesh box = Mesh.CreateFromBox(new BoundingBox(0, 0, 0, 10, 10, 10), 1, 1, 1);
            Assert.Equal(1, box.SolidOrientation());
            using Mesh mirrored = await RhinoHost.RunAsync(Edits.Transformed(box, mirror));
            Point3d center = new(5, 5, 5);
            center.Transform(mirror);
            Assert.All(Enumerable.Range(0, mirrored.Faces.Count), face => Assert.True(mirrored.FaceNormals[face] * (mirrored.Faces.GetFaceCenter(face) - center) > 0d));
            Assert.Equal(1, mirrored.SolidOrientation());
        });

    // --- [GENERATORS]

    private static readonly Gen<Transform> s_mirror =
        ModelGrid.Point.Select(ModelGrid.Offset.Where(static normal => normal.Length > 1d), static (origin, normal) => Transform.Mirror(new Plane(origin, normal)));
}
