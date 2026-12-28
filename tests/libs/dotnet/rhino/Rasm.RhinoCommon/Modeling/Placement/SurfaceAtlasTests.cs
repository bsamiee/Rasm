using Rasm.RhinoCommon.Modeling.Placement;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Modeling.Placement;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class SurfaceAtlasTests {
    private static readonly SurfaceAtlas s_atlas = new(0.02);

    [Fact]
    public async Task AChartStandsAsItsWallOrItsHalfDomeDoes() {
        using Mesh wall = Mesh.CreateFromBox(new BoundingBox(0, 0, 0, 1, 10, 4), 1, 5, 2);
        Assert.NotNull(wall);
        using Mesh sphere = Mesh.CreateFromSphere(new Sphere(new Plane(Point3d.Origin, Vector3d.ZAxis, Vector3d.YAxis), 3d), 48, 24);
        using Mesh niche = Assert.IsType<Mesh[]>(sphere.Split(Plane.WorldYZ))[0];
        using AtlasMesh plumb = await RhinoHost.RunAsync(s_atlas.Run(ModelGrid.Model, wall));
        using AtlasMesh round = await RhinoHost.RunAsync(s_atlas.Run(ModelGrid.Model, niche));
        Assert.All(Edges(plumb).Where(static edge => edge.Rise > 0d), static edge => Assert.Equal(edge.Rise, edge.Up, 1e-2));
        Assert.True(Edges(round).Sum(static edge => edge.Rise * edge.Up) > 0.5 * Edges(round).Sum(static edge => edge.Rise * edge.Rise));
    }

    private static (double Rise, double Up)[] Edges(AtlasMesh atlas)
        => [.. atlas.Mesh.Faces.SelectMany(static face => Seq((face.A, face.B), (face.B, face.C), (face.C, face.A))).Select(edge => (
            atlas.Mesh.Vertices.Point3dAt(edge.Item2).Z - atlas.Mesh.Vertices.Point3dAt(edge.Item1).Z,
            s_atlas.Texel * atlas.Texels.Height * (atlas.Mesh.TextureCoordinates[edge.Item2].Y - atlas.Mesh.TextureCoordinates[edge.Item1].Y)))];
}
