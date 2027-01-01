using System.Numerics;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Materials.Forming;
using Rasm.Materials.Maps;
using Rasm.Materials.Tests.Designs;
using Rasm.Testing;
using Xunit;

namespace Rasm.Materials.Tests.Forming;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MaterialProgramTests(MaterialSheets sheets) : IClassFixture<MaterialSheets> {
    [Fact]
    public async Task AuthoredAndPictureDrivenControlsReachTheBakedSurfaceAndItsSinglePoints() {
        material_texture coated = sheets.Texture with { normal = Vector3.UnitZ, metalness = 0.375f, roughness = 0.125f, film = 0.5f };
        using MaterialProgram program = await sheets.Library.Compile(sheets.Halved(coated, static sheet =>
            sheet.Control("sheet", static (ref material_texture stage) => ref stage.roughness).Follow("halves", (0d, 0.25f), (1d, 0.75f)))).RunTestAsync();

        MaterialMaps maps = await program.Bake(new MaterialDomain.Tile(PixelExtent.Validated(32, 16).ThrowIfFail()) { Width = UnitsNet.Length.FromMillimeters(32), Edges = (WrapMode.Clamp, WrapMode.Clamp) }, [
            MaterialProperty.Conductor, MaterialProperty.SpecularRoughness, MaterialProperty.SpecularIor, MaterialProperty.ThinFilmThickness, MaterialProperty.ThinFilmIor,
        ]).RunTestAsync();

        Assert.Equal(0.625f, Surface(maps, new(27, 13)).roughness, 1e-5f);
        shading_surface_properties left = Surface(maps, new(5, 2));
        Expect.Close([0.375f, 0.375f, 1.75f, 0.5f, 1.375f], [left.conductor[3], left.roughness, left.ior, left.film_thickness, left.film_ior], 1e-5f);

        ImmutableArray<Vector4> sampled = await program.Sample(MaterialProperty.Conductor, new[] { Vector3.Zero, Vector3.One }, UnitsNet.Length.FromMillimeters(1)).RunTestAsync();
        Assert.Equal(2, sampled.Length);
        Assert.All(sampled, static value => Expect.Close(new Vector4(0.5f, 0.25f, 0.125f, 0.375f), value, 1e-5));
    }

    private static shading_surface_properties Surface(MaterialMaps maps, System.Drawing.Point texel)
        => maps.Sample(texel).IfNone(static () => throw new InvalidOperationException(nameof(MaterialMaps.Sample))).surface;

}
