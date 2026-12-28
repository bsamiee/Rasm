using System.Numerics;
using MaterialStudio.Delivery;
using Rasm.Imaging.Pixels;
using Rasm.Materials;
using Rasm.Materials.Maps;
using Rasm.RhinoCommon.Render.Materials;
using Rhino.DocObjects;
using Xunit;

namespace MaterialStudio.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class DeliveryTests {
    [Fact]
    public void TheMapsOfAnObjectCarryAMetalsColorAsReflectanceAndAnEvenLightAtItsStrength() {
        PixelFrame colors = PixelFrame.Row([new Vector4(0.9f, 0.6f, 0.2f, 1f), new Vector4(0.4f, 0.3f, 0.1f, 1f)], new PixelContent.Values()).ThrowIfFail();
        MaterialMaps maps = ObjectMaps.Joined([
            new MaterialSlot(TextureType.PBR_BaseColor, [], Textured: true),
            new MaterialSlot(TextureType.PBR_Metallic, [1f, 1f, 1f], Textured: false),
            new MaterialSlot(TextureType.PBR_Emission, [0.5f, 0.5f, 0.5f], Textured: false),
        ], HashMap((TextureType.PBR_BaseColor, colors)), emission: 200d, relief: 0d).ThrowIfFail();

        Assert.Equal(new Vector4(0.4f, 0.3f, 0.1f, 1f), maps.Sample(new System.Drawing.Point(1, 0), material_property.conductor));
        Assert.Equal(new Vector4(0.5f, 0.5f, 0.5f, 200f), maps.Range(material_property.emission).Most);
        Assert.False(maps.Range(material_property.emission).Varies(0));
    }

    [Fact]
    public void AnObjectInMillimetersWithZUpLeavesInMetersWithYUpAtItsPlace() {
        using Mesh wall = new();
        _ = wall.Vertices.AddVertices([new Point3d(1_000d, 2_000d, 3_000d), new Point3d(3_000d, 2_000d, 3_000d), new Point3d(3_000d, 2_000d, 7_000d), new Point3d(1_000d, 2_000d, 7_000d)]);
        _ = wall.Faces.AddFace(0, 1, 2, 3);
        _ = wall.Normals.ComputeNormals();
        (Seq<Vector3> corners, (double X, double Y, double Z) origin, Vector3 facing) = ObjectMaps.Body(wall, meters: 0.001) switch {
            var body => (toSeq(body.Positions.ToArray()).Map(at => Vector3.Transform(at, body.Frame)).Strict(), body.Origin, Vector3.TransformNormal(body.Normals.Values.Span[0], body.Frame)),
        };

        Assert.Equal((2d, 5d, -2d), (double.Round(origin.X, 9), double.Round(origin.Y, 9), double.Round(origin.Z, 9)));
        Assert.Equal([new(-1f, -2f, 0f), new(1f, -2f, 0f), new(1f, 2f, 0f), new(-1f, 2f, 0f)], corners.Map(static at => Vector3.Round(at, 5)));
        Assert.True(facing.Z > 0f);
    }
}
