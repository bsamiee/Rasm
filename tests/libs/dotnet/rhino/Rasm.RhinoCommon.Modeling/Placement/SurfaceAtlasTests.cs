using Rasm.RhinoCommon.Modeling.Placement;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Placement;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class SurfaceAtlasTests {
    private static readonly SurfaceAtlas s_atlas = new(0.02);

    [Fact]
    public async Task EveryFaceOfAWallGetsItsOwnPlaceAtItsTrueSize() {
        using Mesh wall = Mesh.CreateFromBox(new BoundingBox(0, 0, 0, 10, 1, 4), 5, 1, 2);
        using AtlasMesh atlas = await RhinoHost.RunAsync(s_atlas.Run(ModelGrid.Model, wall));
        BoundingBox[] charts = [.. atlas.Charts.Index().GroupBy(static row => row.Item, row => atlas.Mesh.Faces[row.Index])
            .Select(chart => new BoundingBox(chart.SelectMany(static face => Seq(face.A, face.B, face.C)).Select(vertex => At(atlas, vertex))))];
        Assert.Equal(6, charts.Length);
        Assert.Equal(108d, Covered(atlas), 1e-3);
        Assert.All(charts, (box, index) => {
            Assert.True(box is { Min.X: > 0d, Min.Y: > 0d, Max.X: < 1d, Max.Y: < 1d });
            Assert.DoesNotContain(charts[..index], other => BoundingBox.Intersection(box, other).IsValid);
        });
    }

    [Fact]
    public async Task AChartStandsAsItsWallDoesAndAHalfDomeKeepsItsRiseAndItsArea() {
        using Mesh wall = Mesh.CreateFromBox(new BoundingBox(0, 0, 0, 1, 10, 4), 1, 5, 2);
        using Mesh niche = Mesh.CreateFromSphere(new Sphere(new Plane(Point3d.Origin, Vector3d.ZAxis, Vector3d.YAxis), 3d), 48, 24).Split(Plane.WorldYZ)[0];
        using AtlasMesh plumb = await RhinoHost.RunAsync(s_atlas.Run(ModelGrid.Model, wall));
        using AtlasMesh round = await RhinoHost.RunAsync(s_atlas.Run(ModelGrid.Model, niche));
        Assert.All(Edges(plumb).Where(static edge => edge.Rise > 0d), static edge => Assert.Equal(edge.Rise, edge.Up, 1e-2));
        Assert.True(Edges(round).Sum(static edge => edge.Rise * edge.Up) > 0.5 * Edges(round).Sum(static edge => edge.Rise * edge.Rise));
        using AreaMassProperties dome = AreaMassProperties.Compute(niche);
        Assert.Single(round.Charts.Distinct());
        Assert.Equal(1d, Covered(round) / dome.Area, 1e-3);
    }

    private static (double Rise, double Up)[] Edges(AtlasMesh atlas)
        => [.. atlas.Mesh.Faces.SelectMany(static face => Seq((face.A, face.B), (face.B, face.C), (face.C, face.A))).Select(edge => (
            atlas.Mesh.Vertices.Point3dAt(edge.Item2).Z - atlas.Mesh.Vertices.Point3dAt(edge.Item1).Z,
            s_atlas.Texel * atlas.Texels.Height * (At(atlas, edge.Item2).Y - At(atlas, edge.Item1).Y)))];

    private static double Covered(AtlasMesh atlas)
        => atlas.Mesh.Faces.Sum(face => Vector3d.CrossProduct(At(atlas, face.B) - At(atlas, face.A), At(atlas, face.C) - At(atlas, face.A)).Z / 2d)
            * atlas.Texels.Width * atlas.Texels.Height * s_atlas.Texel * s_atlas.Texel;

    private static Point3d At(AtlasMesh atlas, int vertex) => new(atlas.Mesh.TextureCoordinates[vertex].X, atlas.Mesh.TextureCoordinates[vertex].Y, 0d);
}
