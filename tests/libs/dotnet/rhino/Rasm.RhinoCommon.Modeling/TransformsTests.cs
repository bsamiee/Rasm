using CsCheck;
using Rasm.RhinoCommon.Modeling.Deformation;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests;

public sealed class TransformsTests {
    [Fact]
    public Task MirroredSolidStaysOutwardWithItsVolume()
        => s_mirror.SampleAsync(static async mirror => {
            using Brep? built = new Box(new BoundingBox(0, 0, 0, 10, 10, 10)).ToBrep();
            Brep box = Assert.IsType<Brep>(built);
            using Brep mirrored = await RhinoHost.RunAsync(new Transformed<Brep>(mirror).Run(ModelGrid.Model, box).Bind(static made => made.Only));
            Assert.Equal(BrepSolidOrientation.Outward, mirrored.SolidOrientation);
            Assert.InRange(mirrored.GetBoundingBox(accurate: true).Center.DistanceTo(mirror * new Point3d(5, 5, 5)), 0d, ModelGrid.Model.Absolute);
            Assert.Equal(1000d, mirrored.GetVolume(), box.GetArea() * ModelGrid.Model.Absolute);
        });

    [Fact]
    public Task MirroredMeshStaysOutwardWithEveryFacePointingAway()
        => s_mirror.SampleAsync(static async mirror => {
            using Mesh? created = Mesh.CreateFromBox(new BoundingBox(0, 0, 0, 10, 10, 10), 1, 1, 1);
            Mesh box = Assert.IsType<Mesh>(created);
            using Mesh mirrored = await RhinoHost.RunAsync(new Transformed<Mesh>(mirror).Run(ModelGrid.Model, box).Bind(static made => made.Only));
            Point3d center = mirror * new Point3d(5, 5, 5);
            Assert.All(Enumerable.Range(0, mirrored.Faces.Count), face => Assert.True(mirrored.FaceNormals[face] * (mirrored.Faces.GetFaceCenter(face) - center) > 0d));
            Assert.InRange(mirrored.GetBoundingBox(accurate: true).Center.DistanceTo(center), 0d, ModelGrid.Model.Absolute);
        });

    private static readonly Gen<Transform> s_mirror =
        ModelGrid.Point.Select(ModelGrid.Offset.Where(static normal => normal.Length > 1d), static (origin, normal) => Transform.Mirror(new Plane(origin, normal)));
}
