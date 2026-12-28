using Rasm.RhinoCommon.Modeling.Placement;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Placement;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class SurfaceAtlasTests {
    [Fact]
    public async Task EveryFaceOfAWallGetsItsOwnPlaceAtItsTrueSize() {
        using Mesh wall = Mesh.CreateFromBox(new BoundingBox(0, 0, 0, 10, 1, 4), 5, 1, 2);
        using AtlasMesh atlas = await RhinoHost.RunAsync(new SurfaceAtlas(0.02).Run(ModelGrid.Model, wall));
        Assert.Equal(6, atlas.Charts.Distinct().Count);
        Assert.Equal(108d, Covered(atlas), 1e-3);
        Assert.All(Boxes(atlas), box => Assert.True(box.Box.Min.X > 0d && box.Box.Min.Y > 0d && box.Box.Max.X < 1d && box.Box.Max.Y < 1d));
        Assert.DoesNotContain(Boxes(atlas).SelectMany(first => Boxes(atlas).Select(second => (first, second))),
            static pair => pair.first.Chart < pair.second.Chart && BoundingBox.Intersection(pair.first.Box, pair.second.Box).IsValid);
    }

    [Fact]
    public async Task AChartStandsAsItsWallOrItsHalfDomeDoes() {
        using Mesh wall = Mesh.CreateFromBox(new BoundingBox(0, 0, 0, 1, 10, 4), 1, 5, 2);
        using Mesh niche = Mesh.CreateFromSphere(new Sphere(new Plane(Point3d.Origin, Vector3d.ZAxis, Vector3d.YAxis), 3d), 48, 24).Split(Plane.WorldYZ)[0];
        using AtlasMesh plumb = await RhinoHost.RunAsync(new SurfaceAtlas(0.02).Run(ModelGrid.Model, wall));
        using AtlasMesh round = await RhinoHost.RunAsync(new SurfaceAtlas(0.02).Run(ModelGrid.Model, niche));
        Assert.All(Edges(plumb).Where(static edge => edge.Rise > 0d), static edge => Assert.Equal(edge.Rise, edge.Up, 1e-2));
        Assert.True(Edges(round).Sum(static edge => edge.Rise * edge.Up) > 0.5 * Edges(round).Sum(static edge => edge.Rise * edge.Rise));
    }

    [Fact]
    public async Task ADomeKeepsItsAreaWhenItCannotUnrollFlat() {
        Sphere dome = new(Point3d.Origin, 3d);
        using Mesh mesh = Mesh.CreateFromSphere(dome, 48, 24);
        using AtlasMesh atlas = await RhinoHost.RunAsync(new SurfaceAtlas(0.02).Run(ModelGrid.Model, mesh));
        using AreaMassProperties properties = AreaMassProperties.Compute(mesh);
        Assert.Equal(1, atlas.Charts.Distinct().Count);
        Assert.Equal(1d, Covered(atlas) / properties.Area, 1e-3);
    }

    private static Seq<(int Chart, BoundingBox Box)> Boxes(AtlasMesh atlas)
        => toSeq(atlas.Charts.Index().GroupBy(static row => row.Item, row => atlas.Mesh.Faces[row.Index])
            .Select(chart => (chart.Key, new BoundingBox(chart.SelectMany(static face => Seq(face.A, face.B, face.C)).Select(vertex => At(atlas, vertex)))))).Strict();

    private static (double Rise, double Up)[] Edges(AtlasMesh atlas)
        => [.. atlas.Mesh.Faces.SelectMany(static face => Seq((face.A, face.B), (face.B, face.C), (face.C, face.A))).Select(edge => (
            atlas.Mesh.Vertices.Point3dAt(edge.Item2).Z - atlas.Mesh.Vertices.Point3dAt(edge.Item1).Z,
            0.02 * atlas.Texels.Height * (At(atlas, edge.Item2).Y - At(atlas, edge.Item1).Y)))];

    private static double Covered(AtlasMesh atlas)
        => atlas.Mesh.Faces.Sum(face => {
            (Vector3d along, Vector3d across) = (At(atlas, face.B) - At(atlas, face.A), At(atlas, face.C) - At(atlas, face.A));
            return Vector3d.CrossProduct(along, across).Z / 2d;
        }) * atlas.Texels.Width * atlas.Texels.Height * 0.02 * 0.02;

    private static Point3d At(AtlasMesh atlas, int vertex) => new(atlas.Mesh.TextureCoordinates[vertex].X, atlas.Mesh.TextureCoordinates[vertex].Y, 0d);
}
