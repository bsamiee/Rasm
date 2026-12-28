using System.Numerics;
using System.Runtime.Intrinsics;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Materials.Designs;
using Rasm.Materials.Forming;
using Rasm.Materials.Maps;
using Rasm.Testing;
using Xunit;

namespace Rasm.Materials.Tests.Forming;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MaterialProgramTests : IDisposable {
    private static readonly material_texture s_authored = new() {
        color = Vector128.Create(0.5f, 0.25f, 0.125f, 1f), normal = Vector3.UnitZ, metalness = 0.375f, roughness = 0.25f, ior = 1.75f, film = 0.5f, film_ior = 1.375f,
    };

    private readonly MaterialLibrary _library = MaterialLibrary.Open().Run();

    public void Dispose() => _library.Dispose();

    [Fact]
    public async Task AuthoredAndPictureDrivenControlsReachTheBakedSurfaceAndItsSinglePoints() {
        CancellationToken token = TestContext.Current.CancellationToken;
        using MaterialProgram program = await _library.Compile(Halved()).RunAsync(token);

        MaterialMaps maps = await program.Bake(new MaterialDomain.Tile(PixelExtent.Validated(32, 16).ThrowIfFail()) { Width = UnitsNet.Length.FromMillimeters(32), Edges = (WrapMode.Clamp, WrapMode.Clamp) }, [
            material_property.conductor, material_property.specular_roughness, material_property.specular_ior, material_property.thin_film_thickness, material_property.thin_film_ior,
        ]).RunAsync(token);

        metal_surface_properties left = Surface(maps, new(5, 2));
        Expect.Close([0.375f, 0.375f, 1.75f, 0.5f, 1.375f], [left.conductor[3], left.roughness, left.ior, left.film_thickness, left.film_ior], 1e-5f);
        Assert.Equal(0.625f, Surface(maps, new(27, 13)).roughness, 1e-5f);

        ImmutableArray<Vector4> sampled = await program.Sample(material_property.conductor, new[] { Vector3.Zero, Vector3.One }, UnitsNet.Length.FromMillimeters(1)).RunAsync(token);
        Assert.Equal(2, sampled.Length);
        Assert.All(sampled, static value => Expect.Close(new Vector4(0.5f, 0.25f, 0.125f, 0.375f), value, 1e-5));
    }

    // --- [FIXTURES]

    private MaterialDesign Halved() {
        MaterialDesign sheet = MaterialDesign.Of("sheet", s_authored, _library).ThrowIfFail();
        return sheet.Edit(
            MaterialEdit.Field("halves", new field_picture { sampling = field_sampling.nearest }),
            MaterialEdit.Set($"halves.{nameof(field_picture.picture)}", PixelFrame.Row([new Vector4(0.25f), new Vector4(0.75f)], new PixelContent.Values()).ThrowIfFail()),
            sheet.Control("sheet", static (ref material_texture stage) => ref stage.roughness).Follow("halves", (0d, 0.25f), (1d, 0.75f))).ThrowIfFail();
    }

    private static metal_surface_properties Surface(MaterialMaps maps, System.Drawing.Point texel)
        => maps.Sample(texel).IfNone(static () => throw new InvalidOperationException(nameof(MaterialMaps.Sample))).surface;
}
