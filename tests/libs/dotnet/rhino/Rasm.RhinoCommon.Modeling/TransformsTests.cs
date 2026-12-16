using CsCheck;
using Rasm.RhinoCommon.Modeling.Deformation;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests;

public sealed class TransformsTests {
    [Fact]
    public Task MirroredSolidStaysOutwardWithItsVolume()
        => ModelGrid.Mirror.SampleAsync(static async mirror => {
            using Brep box = new Box(new BoundingBox(0, 0, 0, 10, 10, 10)).ToBrep();
            using Brep mirrored = await RhinoHost.RunAsync(new Transformed<Brep>(mirror).Run(ModelGrid.Model, box).Bind(static made => made.Only));
            Assert.Equal(BrepSolidOrientation.Outward, mirrored.SolidOrientation);
            RhinoHost.PointsClose(mirror * new Point3d(5, 5, 5), mirrored.GetBoundingBox(accurate: true).Center, ModelGrid.Model.Absolute);
            Assert.Equal(1000d, mirrored.GetVolume(), box.GetArea() * ModelGrid.Model.Absolute);
        });

    [Fact]
    public Task MirroredMeshStaysOutwardWithEveryFacePointingAway()
        => ModelGrid.Mirror.SampleAsync(static async mirror => {
            using Mesh box = Mesh.CreateFromBox(new BoundingBox(0, 0, 0, 10, 10, 10), 1, 1, 1);
            using Mesh mirrored = await RhinoHost.RunAsync(new Transformed<Mesh>(mirror).Run(ModelGrid.Model, box).Bind(static made => made.Only));
            Point3d center = mirror * new Point3d(5, 5, 5);
            Assert.Equal(6, mirrored.Faces.Count);
            Assert.All(Enumerable.Range(0, mirrored.Faces.Count), face => {
                MeshFace quad = mirrored.Faces[face];
                Point3d a = mirrored.Vertices.Point3dAt(quad.A);
                Vector3d normal = Vector3d.CrossProduct(mirrored.Vertices.Point3dAt(quad.B) - a, mirrored.Vertices.Point3dAt(quad.C) - a);
                Assert.True(normal * (a - center) > 0d);
            });
            RhinoHost.PointsClose(center, mirrored.GetBoundingBox(accurate: true).Center, ModelGrid.Model.Absolute);
        });

}
