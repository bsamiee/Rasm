using System.Numerics;
using System.Runtime.InteropServices;
using System.Runtime.Intrinsics;
using Metal;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Materials.Designs;
using Rasm.Materials.Maps;
using Rasm.Metal;
using Rasm.Metal.Commands;
using Rasm.Metal.Frames;
using Rasm.Metal.Textures;
using Rasm.Testing;
using Xunit;

namespace Rasm.Materials.Metal.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MaterialProgramTests : IDisposable {
    private static readonly material_texture s_authored = new() {
        color = Vector128.Create(0.5f, 0.25f, 0.125f, 1f), normal = Vector3.UnitZ, metalness = 0.375f, roughness = 0.25f, ior = 1.75f, film = 0.5f, film_ior = 1.375f,
    };

    private static readonly MaterialDomain.Tile s_panel = Panel(32, 16);

    private readonly MetalMaterials _library = MetalMaterials.Open(Some(Assert.IsType<IMTLDevice>(MTLDevice.SystemDefault, exactMatch: false))).Run();

    public void Dispose() => _library.Dispose();

    // --- [RESULTS]

    [Fact]
    public async Task AuthoredAndPictureDrivenControlsReachTheBakedSurface() {
        CancellationToken token = TestContext.Current.CancellationToken;
        using MaterialProgram program = await _library.Compile(Halved()).RunAsync(token);

        MaterialMaps maps = await program.Bake(s_panel, [
            material_property.conductor, material_property.specular_roughness, material_property.specular_ior, material_property.thin_film_thickness, material_property.thin_film_ior,
        ]).RunAsync(token);

        metal_surface_properties left = Surface(maps, new(5, 2));
        Expect.Close([0.375f, 0.375f, 1.75f, 0.5f, 1.375f], [left.conductor[3], left.roughness, left.ior, left.film_thickness, left.film_ior], 1e-5f);
        Assert.Equal(0.625f, Surface(maps, new(27, 13)).roughness, 1e-5f);
    }

    [Fact]
    public async Task SinglePointsOfTheMaterialShowItsAuthoredValues() {
        CancellationToken token = TestContext.Current.CancellationToken;
        using MaterialProgram program = await _library.Compile(Even(s_authored)).RunAsync(token);

        ImmutableArray<Vector4> sampled = await program.Sample(material_property.conductor, new[] { Vector3.Zero, Vector3.One }, UnitsNet.Length.FromMillimeters(1)).RunAsync(token);

        Assert.Equal(2, sampled.Length);
        Assert.All(sampled, static value => Expect.Close(new Vector4(0.5f, 0.25f, 0.125f, 0.375f), value, 1e-5));
    }

    [Fact]
    public async Task APictureOnTheGpuStaysOnceItsBakeIsDropped() {
        CancellationToken token = TestContext.Current.CancellationToken;
        MaterialProgram program = await _library.Compile(Halved()).RunAsync(token);
        MaterialRaster raster = await program.Raster(s_panel).RunAsync(token);
        using MaterialPlanes planes = await raster.Planes([material_property.specular_roughness, material_property.specular_ior], reduction: 2).RunAsync(token);

        raster.Dispose();
        program.Dispose();

        TextureLease formed = Assert.Single(planes.Textures).Texture;
        PixelFrame picture = await Copied(formed).RunAsync(token);
        Assert.Equal((16, 8), (picture.Extent.Width, picture.Extent.Height));
        Assert.Equal((0.375f, 0.625f), (picture.View.Span[1, 2].X, picture.View.Span[6, 13].X));
        Assert.Equal(1.75f, planes.Measure.Constants.Texel.surface.ior);
    }

    // --- [STEPS]

    [Fact]
    public async Task AWindowWrittenInStepsHoldsWhatOneCallWrites() {
        CancellationToken token = TestContext.Current.CancellationToken;
        MaterialDomain.Tile wall = Panel(4096, 2048);
        using MaterialProgram program = await _library.Compile(Halved()).RunAsync(token);
        using MaterialRaster raster = await program.Raster(wall).RunAsync(token);
        using TextureLease target = await Target(wall.Extent, lanes: 1).RunAsync(token);
        MaterialWindow window = new() { Planes = [new(target.Texture, MaterialPlane.Every(material_property.specular_roughness))] };

        double first = await raster.Advance(1u, window).RunAsync(token);
        double last = first;
        while (last < 1d)
            last = await raster.Advance(1u, window).RunAsync(token);

        Assert.InRange(first, double.Epsilon, double.BitDecrement(1d));
        PixelFrame written = MaterialProgram.Read(target.Texture, wall.Extent, 1, new PixelContent.Values());
        Assert.Equal((0.375f, 0.625f), (written.View.Span[3, 2047].X, written.View.Span[2044, 2048].X));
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

    // --- [COMMANDS]

    [Fact]
    public async Task ABakeInTheCallersCommandBufferIsRefusedUntilTimedAndThenWritesTheSame() {
        CancellationToken token = TestContext.Current.CancellationToken;
        using MaterialProgram program = await _library.Compile(Even(s_authored)).RunAsync(token);
        using MaterialRaster raster = await program.Raster(s_panel).RunAsync(token);
        using TextureLease target = await Target(s_panel.Extent, lanes: 4).RunAsync(token);
        MaterialWindow window = new() { Planes = [new(target.Texture, MaterialPlane.Every(material_property.conductor))] };
        Vector4[] cleared = GC.AllocateArray<Vector4>(s_panel.Extent.Width * s_panel.Extent.Height, pinned: true);
        await Expect.FailReasonAsync(Encoded(raster, window), MaterialReason.Unsupported);
        await raster.Write(window).RunAsync(token);
        target.Texture.ReplaceRegion(MTLRegion.Create2D(0, 0, s_panel.Extent.Width, s_panel.Extent.Height), 0,
            Marshal.UnsafeAddrOfPinnedArrayElement(cleared, 0), (nuint)(s_panel.Extent.Width * Marshal.SizeOf<Vector4>()));

        await Encoded(raster, window).RunAsync(token);

        PixelFrame written = MaterialProgram.Read(target.Texture, s_panel.Extent, 4, new PixelContent.Values());
        Assert.All(written.View.ToArray().Cast<Vector4>(), static value => Expect.Close(new Vector4(0.5f, 0.25f, 0.125f, 0.375f), value, 1e-5));
    }

    private IO<Unit> Encoded(MaterialRaster raster, MaterialWindow window)
        => (from renderer in _library.Renderer
            from command in use(IO.lift(() => Optional(renderer.Queue.CommandBuffer()).ToFin(Fault.Of(MetalReason.Refused, nameof(renderer.Queue)))))
            from encoded in raster.Encode(command, window)
            from submission in Submission.Of(command)
            from completed in submission.Completed
            select completed).Bracket();

    // --- [FIXTURES]

    private static MaterialDomain.Tile Panel(int width, int height)
        => new(PixelExtent.Validated(width, height).ThrowIfFail()) { Width = UnitsNet.Length.FromMillimeters(width), Edges = (WrapMode.Clamp, WrapMode.Clamp) };

    private MaterialDesign Even(material_texture record) => MaterialDesign.Of(MaterialSurface.Of(record), _library).ThrowIfFail();

    private MaterialDesign Halved() {
        PixelFrame picture = PixelFrame.Row([new Vector4(0.25f), new Vector4(0.75f)], new PixelContent.Values()).ThrowIfFail();
        MaterialField halves = MaterialField.Of("halves", new field_picture { sampling = field_sampling.nearest },
            slots: [MaterialSlot.Picture(static (ref field_picture field) => ref field.picture, picture)]);
        return MaterialDesign.Of(MaterialSurface.Of(s_authored,
            MaterialSlot.Follow(static (ref material_texture stage) => ref stage.roughness, halves, (0d, 0.25f), (1d, 0.75f))), _library).ThrowIfFail();
    }

    private static metal_surface_properties Surface(MaterialMaps maps, System.Drawing.Point texel)
        => maps.Sample(texel).IfNone(static () => throw new InvalidOperationException(nameof(MaterialMaps.Sample))).surface;

    private IO<TextureLease> Target(PixelExtent extent, int lanes) => _library.Renderer.Bind(renderer => IO.lift(() => renderer.Textures.Mapped(MaterialProgram.Shape(extent, lanes))));

    private IO<PixelFrame> Copied(TextureLease formed)
        => (from renderer in _library.Renderer
            from mapped in use(renderer.Mapped(formed))
            select MaterialProgram.Read(mapped.Texture, formed.Shape.Extent, 1, new PixelContent.Values())).Bracket();
}
