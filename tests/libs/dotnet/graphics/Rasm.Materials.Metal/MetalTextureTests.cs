using System.Numerics;
using System.Runtime.Intrinsics;
using Metal;
using Rasm.Imaging;
using Rasm.Imaging.Pixels;
using Rasm.Materials.Designs;
using Rasm.Materials.Forming;
using Rasm.Metal;
using Rasm.Metal.Commands;
using Rasm.Testing;
using Xunit;

namespace Rasm.Materials.Metal.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MetalTextureTests : IDisposable {
    private static readonly PixelExtent s_extent = PixelExtent.Validated(32, 16).ThrowIfFail();
    private static readonly MaterialDomain.Tile s_panel = new(s_extent) { Width = UnitsNet.Length.FromMillimeters(32), Edges = (WrapMode.Clamp, WrapMode.Clamp) };

    private readonly MetalMaterials _library = MetalMaterials.Open(Some(Assert.IsType<IMTLDevice>(MTLDevice.SystemDefault, exactMatch: false))).Run();

    [Fact]
    public async Task ClosingTheDefaultLeavesOtherCallersAndTheRetainedDesignOnTheSameDevice() {
        using MetalMaterials original = await MetalMaterials.Default.RunTestAsync();
        using MetalMaterials sibling = await MetalMaterials.Default.RunTestAsync();
        MaterialDesign design = MaterialDesign.Of(MaterialEdit.Empty, original).ThrowIfFail();
        MetalRenderer renderer = await original.Renderer.RunTestAsync();

        original.Dispose();

        using MetalMaterials replacement = await MetalMaterials.Default.RunTestAsync();
        using MetalMaterials owner = await MetalMaterials.For(design).RunTestAsync();
        using MetalRenderer retained = await renderer.With().RunTestAsync();
        Assert.All([sibling, replacement, owner], library => {
            Assert.False(library.IsClosed);
            Assert.NotSame(original.Scenes, library.Scenes);
            Assert.Equal(design, library.Design(design.To()).ThrowIfFail());
        });
        Assert.Same(renderer.Textures, retained.Textures);
        Assert.True(design.Library.ThrowIfFail().IsClosed);
    }

    [Fact]
    public async Task ARasterKeepsTheHeightsItWasGivenOnceTheirOwnerLetsGoAndLeasesAgain() {
        using MaterialProgram program = await _library.Compile(MaterialDesign.Of(MaterialEdit.Empty, _library).ThrowIfFail()).RunTestAsync();
        using SurfaceTexture heights = await _library.Texture(s_extent, lanes: 1).RunTestAsync();
        heights.Texels<float>().Fill(0.002f);
        using MaterialRaster raster = await program.Raster(s_panel with { Surroundings = new() { Supplies = [new(heights, MaterialProperty.Height)] } }).RunTestAsync();

        heights.Dispose();
        using SurfaceTexture next = await _library.Texture(s_extent, lanes: 1).RunTestAsync();
        next.Texels<float>().Fill(0.009f);
        MaterialMeasure measure = await raster.Measure([MaterialProperty.Height]).RunTestAsync();

        Assert.Equal(0.002f, measure.Constants.Texel.height, 1e-6f);
    }

    [Fact]
    public async Task ABakeInTheCallersCommandBufferIsRefusedUntilTimedAndThenWritesTheSame() {
        MaterialDesign sheet = MaterialDesign.Of("sheet", new material_texture {
            color = Vector128.Create(0.5f, 0.25f, 0.125f, 1f), normal = Vector3.UnitZ, metalness = 0.375f, roughness = 0.25f, ior = 1.75f,
            film_ior = MaterialPresets.material_texture_photograph.Read(static (ref material_texture stage) => ref stage.film_ior).ToFin().ThrowIfFail(),
        }, _library).ThrowIfFail();
        using MaterialProgram program = await _library.Compile(sheet).RunTestAsync();
        using MaterialRaster raster = await program.Raster(s_panel, pace: WorkPace.Maximum).RunTestAsync();
        using SurfaceTexture target = await _library.Texture(s_extent).RunTestAsync();
        MaterialWindow window = new() { Planes = [new(target, MaterialProperty.Conductor)] };
        await Expect.FailReasonAsync(Encoded(raster, window), MaterialReason.Unsupported);
        await raster.Write(window).RunTestAsync();
        target.Texels<Vector4>().Clear();

        await Encoded(raster, window).RunTestAsync();

        Assert.All(target.Texels<Vector4>().ToArray().Cast<Vector4>(), static value => Expect.Close(new Vector4(0.5f, 0.25f, 0.125f, 0.375f), value, 1e-5));
    }

    private IO<Unit> Encoded(MaterialRaster raster, MaterialWindow window)
        => (from renderer in _library.Renderer
            from command in use(IO.lift(() => Optional(renderer.Queue.CommandBuffer()).ToFin(Fault.Of(MetalReason.Refused, nameof(renderer.Queue)))))
            from encoded in raster.Encode(command, window)
            from submission in Submission.Of(command)
            from completed in submission.Completed
            select completed).Bracket();

    public void Dispose() => _library.Dispose();
}
