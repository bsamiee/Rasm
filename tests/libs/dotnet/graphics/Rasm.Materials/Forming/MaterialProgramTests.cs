using System.Numerics;
using System.Runtime.Intrinsics;
using CommunityToolkit.HighPerformance;
using Rasm.Geometry.Curves;
using Rasm.Geometry.Meshes;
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

    private static readonly MaterialDomain.Tile s_panel = Panel(32, 16);

    private readonly MaterialLibrary _library = MaterialLibrary.Open().Run();

    public void Dispose() => _library.Dispose();

    // --- [RESULTS]

    [Fact]
    public async Task AuthoredAndPictureDrivenControlsReachTheBakedSurfaceAndItsSinglePoints() {
        CancellationToken token = TestContext.Current.CancellationToken;
        using MaterialProgram program = await _library.Compile(Halved()).RunAsync(token);

        MaterialMaps maps = await program.Bake(s_panel, [
            material_property.conductor, material_property.specular_roughness, material_property.specular_ior, material_property.thin_film_thickness, material_property.thin_film_ior,
        ]).RunAsync(token);

        metal_surface_properties left = Surface(maps, new(5, 2));
        Expect.Close([0.375f, 0.375f, 1.75f, 0.5f, 1.375f], [left.conductor[3], left.roughness, left.ior, left.film_thickness, left.film_ior], 1e-5f);
        Assert.Equal(0.625f, Surface(maps, new(27, 13)).roughness, 1e-5f);

        ImmutableArray<Vector4> sampled = await program.Sample(material_property.conductor, new[] { Vector3.Zero, Vector3.One }, UnitsNet.Length.FromMillimeters(1)).RunAsync(token);
        Assert.Equal(2, sampled.Length);
        Assert.All(sampled, static value => Expect.Close(new Vector4(0.5f, 0.25f, 0.125f, 0.375f), value, 1e-5));
    }

    [Fact]
    public async Task PlanesOutliveTheRasterAndTheProgramThatFormedThem() {
        CancellationToken token = TestContext.Current.CancellationToken;
        MaterialProgram program = await _library.Compile(Halved()).RunAsync(token);
        MaterialRaster raster = await program.Raster(s_panel).RunAsync(token);
        using MaterialPlanes planes = await raster.Planes([material_property.specular_roughness, material_property.specular_ior], reduction: 2).RunAsync(token);

        raster.Dispose();
        program.Dispose();

        SurfaceTexture formed = Assert.Single(planes.Textures).Texture;
        Assert.Equal((16, 8), (formed.Extent.Width, formed.Extent.Height));
        Assert.Equal((0.375f, 0.625f), (formed.Texels<float>()[1, 2], formed.Texels<float>()[6, 13]));
        Assert.Equal(1.75f, planes.Measure.Constants.Texel.surface.ior);
    }

    // --- [PLACES]

    [Fact]
    public async Task UnitsDrawnAsPathsKeepExactDistancesToTheirEdges() {
        CancellationToken token = TestContext.Current.CancellationToken;
        using MaterialProgram program = await _library.Compile(MaterialDesign.Of(MaterialEdit.Empty, _library).ThrowIfFail()).RunAsync(token);
        GivenOutline.Drawing slabs = new(Slab(2, -12, 14, -2), Slab(18, -14, 30, -2));

        MaterialMaps maps = await program.Bake(s_panel with { Surroundings = new() { Outline = slabs } }, [material_property.edge_distance]).RunAsync(token);

        float[] millimeters = [.. new System.Drawing.Point[] { new(8, 8), new(16, 8), new(24, 8) }
            .Select(texel => 1000f * maps.Sample(texel, material_property.edge_distance).IfNone(static () => throw new InvalidOperationException(nameof(MaterialMaps.Sample))).X)];
        Expect.Close([-3.5f, 1.5f, -5.5f], millimeters, 1e-3f);

        static DrawnUnit Slab(double left, double bottom, double right, double top)
            => new(VectorPath.Of(ArcPolygon.Rectangle(left / 1000d, bottom / 1000d, right / 1000d, top / 1000d)));
    }

    [Fact]
    public async Task AMeshLaidFlatFormsWhereItsChartsLieAndKeepsItsPlacesOnceTheAtlasIsDropped() {
        CancellationToken token = TestContext.Current.CancellationToken;
        uint[] corners = [0, 1, 2, 0, 2, 3];
        MeshBody square = new(new Vector3[] { new(0f, 0f, 0f), new(0.1f, 0f, 0f), new(0.1f, 0.1f, 0f), new(0f, 0.1f, 0f) }, corners) {
            Coordinates = new(new Vector2[] { new(0f, 0f), new(0.5f, 0f), new(0.5f, 1f), new(0f, 1f) }, corners),
        };
        using MaterialProgram program = await _library.Compile(Even(s_authored)).RunAsync(token);
        MaterialAtlas atlas = await MaterialAtlas.Of(_library, square, s_panel.Extent, padding: 0u).RunAsync(token);
        using MaterialRaster raster = await program.Raster(new MaterialDomain.Object(atlas)).RunAsync(token);
        atlas.Dispose();

        MaterialMaps maps = await raster.Maps([material_property.geometry_opacity]).RunAsync(token);

        Assert.Equal((1f, 0f), (Opacity(new(4, 8)), Opacity(new(28, 8))));

        float Opacity(System.Drawing.Point texel) => maps.Sample(texel, material_property.geometry_opacity).IfNone(Vector4.Zero).X;
    }

    [Fact]
    public async Task ATextureOfAnotherLibraryIsRefusedByItsKind() {
        CancellationToken token = TestContext.Current.CancellationToken;
        using MaterialProgram program = await _library.Compile(Even(s_authored)).RunAsync(token);
        using MaterialRaster raster = await program.Raster(s_panel).RunAsync(token);
        using ForeignTexture foreign = new(s_panel.Extent);

        await Expect.FailReasonAsync(raster.Write(new MaterialWindow { Planes = [new(foreign, MaterialPlane.Every(material_property.specular_roughness))] }), MaterialReason.Invalid);
    }

    // --- [STEPS]

    [Fact]
    public async Task AWindowWrittenInStepsHoldsWhatOneCallWrites() {
        CancellationToken token = TestContext.Current.CancellationToken;
        MaterialDomain.Tile wall = Panel(4096, 2048);
        using MaterialProgram program = await _library.Compile(Halved()).RunAsync(token);
        using MaterialRaster raster = await program.Raster(wall).RunAsync(token);
        using SurfaceTexture target = await _library.Texture(wall.Extent, lanes: 1).RunAsync(token);
        MaterialWindow window = new() { Planes = [new(target, MaterialPlane.Every(material_property.specular_roughness))] };

        double first = await raster.Advance(1u, window).RunAsync(token);
        double last = first;
        while (last < 1d)
            last = await raster.Advance(1u, window).RunAsync(token);

        Assert.InRange(first, double.Epsilon, double.BitDecrement(1d));
        Assert.Equal((0.375f, 0.625f), (target.Texels<float>()[3, 2047], target.Texels<float>()[2044, 2048]));
    }

    [Fact]
    public async Task OfThreeEditsAskedForAtOnceTheFirstAndTheLastAreShown() {
        CancellationToken token = TestContext.Current.CancellationToken;
        using MaterialProgram program = await _library.Compile(Even(s_authored)).RunAsync(token);
        using MaterialRaster raster = await program.Raster(s_panel).RunAsync(token);
        Seq<MaterialDesign> edits = Seq(0.5f, 0.625f, 0.75f).Map(roughness => Even(s_authored with { roughness = roughness })).Strict();

        Option<MaterialPlanes>[] shown = await Task.WhenAll(edits.Map(design => raster.Follow(design, [material_property.specular_roughness]).RunAsync(token).AsTask()));

        Assert.Equal([Some(0.5f), None, Some(0.75f)], shown.Select(static planes => planes.Map(static held => held.Measure.Constants.Texel.surface.roughness)));
        Assert.Equal(edits[2], raster.Design);
    }

    // --- [FIXTURES]

    private sealed class ForeignTexture(PixelExtent extent) : SurfaceTexture(extent) {
        public override Span2D<T> Texels<T>() => default;

        public override Option<SurfaceTexture> Retain() => None;

        internal override Unit Detached() => unit;

        private protected override void Release() { }
    }

    private static MaterialDomain.Tile Panel(int width, int height)
        => new(PixelExtent.Validated(width, height).ThrowIfFail()) { Width = UnitsNet.Length.FromMillimeters(width), Edges = (WrapMode.Clamp, WrapMode.Clamp) };

    private MaterialDesign Even(material_texture record) => MaterialDesign.Of("sheet", record, _library).ThrowIfFail();

    private MaterialDesign Halved() {
        MaterialDesign sheet = Even(s_authored);
        return sheet.Edit(
            MaterialEdit.Field("halves", new field_picture { sampling = field_sampling.nearest }),
            MaterialEdit.Set($"halves.{nameof(field_picture.picture)}", PixelFrame.Row([new Vector4(0.25f), new Vector4(0.75f)], new PixelContent.Values()).ThrowIfFail()),
            sheet.Control("sheet", static (ref material_texture stage) => ref stage.roughness).Follow("halves", (0d, 0.25f), (1d, 0.75f))).ThrowIfFail();
    }

    private static metal_surface_properties Surface(MaterialMaps maps, System.Drawing.Point texel)
        => maps.Sample(texel).IfNone(static () => throw new InvalidOperationException(nameof(MaterialMaps.Sample))).surface;
}
