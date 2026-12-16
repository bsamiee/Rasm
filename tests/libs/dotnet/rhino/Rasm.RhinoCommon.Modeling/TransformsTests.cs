using CsCheck;
using Rasm.RhinoCommon.Modeling.Deformation;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class TransformsTests {

    // --- [ORIENTATION]

    [Fact]
    public Task MirroredSolidStaysOutwardWithItsVolume()
        => s_mirror.SampleAsync(static async mirror => {
            using Brep? built = new Box(new BoundingBox(0, 0, 0, 10, 10, 10)).ToBrep();
            Brep box = Assert.IsType<Brep>(built);
            using Brep mirrored = await RhinoHost.RunAsync(new Transformed<Brep>(mirror).Run(ModelGrid.Model, box).Bind(static made => made.Only));
            Assert.Equal(BrepSolidOrientation.Outward, mirrored.SolidOrientation);
            Assert.Equal(1000d, mirrored.GetVolume(), box.GetArea() * ModelGrid.Model.Absolute);
        });

    [Fact]
    public Task MirroredMeshStaysOutwardWithEveryFacePointingAway()
        => s_mirror.SampleAsync(static async mirror => {
            using Mesh? created = Mesh.CreateFromBox(new BoundingBox(0, 0, 0, 10, 10, 10), 1, 1, 1);
            Mesh box = Assert.IsType<Mesh>(created);
            Assert.Equal(1, box.SolidOrientation());
            using Mesh mirrored = await RhinoHost.RunAsync(new Transformed<Mesh>(mirror).Run(ModelGrid.Model, box).Bind(static made => made.Only));
            Point3d center = new(5, 5, 5);
            center.Transform(mirror);
            Assert.All(Enumerable.Range(0, mirrored.Faces.Count), face => Assert.True(mirrored.FaceNormals[face] * (mirrored.Faces.GetFaceCenter(face) - center) > 0d));
            Assert.Equal(1, mirrored.SolidOrientation());
        });

    // --- [GENERATORS]

    private static readonly Gen<Transform> s_mirror =
        ModelGrid.Point.Select(ModelGrid.Offset.Where(static normal => normal.Length > 1d), static (origin, normal) => Transform.Mirror(new Plane(origin, normal)));
}
