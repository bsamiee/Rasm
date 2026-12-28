using System.Numerics;
using System.Runtime.InteropServices;
using System.Runtime.Intrinsics;
using Metal;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Materials.Designs;
using Rasm.Materials.Maps;
using Rasm.Metal;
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

    private static readonly MaterialBaking s_flat = new(new material_placement { texel = 0.001f });

    private readonly IMTLDevice _device = Assert.IsType<IMTLDevice>(MTLDevice.SystemDefault, exactMatch: false);
    private readonly MetalRenderer _renderer;
    private readonly MaterialLibrary _library;

    public MaterialProgramTests() => (_renderer, _library) = (MetalRenderer.For(_device).Run(), MaterialLibrary.Open(_device).Run());

    public void Dispose() {
        _library.Dispose();
        _renderer.Dispose();
    }

    [Fact]
    public async Task AuthoredAndPictureDrivenControlsReachTheBakedAndSampledSurface() {
        PixelFrame picture = PixelFrame.Row([new Vector4(0.5f), new Vector4(0.5f)], new PixelContent.Values()).ThrowIfFail();
        MaterialSurface surface = MaterialSurface.Of(s_authored, MaterialSurface.Vary(static (ref material_texture stage) => ref stage.roughness, 0.25f, 0.75f, picture));
        CancellationToken token = TestContext.Current.CancellationToken;
        using MaterialProgram program = await MaterialProgram.Compiled(_library, _renderer.Textures, surface).RunAsync(token);
        MaterialMaps maps = await program.Read(_renderer, PixelExtent.Validated(8, 4).ThrowIfFail(), s_flat,
            [material_property.conductor, material_property.roughness, material_property.ior, material_property.film_thickness, material_property.film_ior]).RunAsync(token);
        ImmutableArray<Vector4> sampled = await program.Sample(material_property.conductor, new[] { Vector3.Zero, Vector3.One }, UnitsNet.Length.FromMillimeters(1)).RunAsync(token);
        metal_surface_properties baked = maps.Sample(new(5, 2)).IfNone(static () => throw new InvalidOperationException(nameof(MaterialMaps.Sample))).surface;

        Expect.Close([0.375f, 0.5f, 1.75f, 0.5f, 1.375f], [baked.conductor[3], baked.roughness, baked.ior, baked.film_thickness, baked.film_ior], 1e-5f);
        Assert.All(sampled, static value => Expect.Close(new Vector4(0.5f, 0.25f, 0.125f, 0.375f), value, 1e-5));
    }

    [Fact]
    public async Task ABakeInTheCallersCommandBufferIsRefusedUntilTimedAndThenWritesTheSame() {
        CancellationToken token = TestContext.Current.CancellationToken;
        PixelExtent extent = PixelExtent.Validated(32, 32).ThrowIfFail();
        using MaterialProgram program = await MaterialProgram.Compiled(_library, _renderer.Textures, MaterialSurface.Of(s_authored)).RunAsync(token);
        using TextureLease target = _renderer.Textures.Mapped(new TextureShape(extent, MTLPixelFormat.RGBA32Float, MTLTextureUsage.ShaderRead | MTLTextureUsage.ShaderWrite)).ThrowIfFail();
        MaterialBaking baking = s_flat with { Planes = [new(material_property.conductor, target.Texture)] };
        Vector4[] written = GC.AllocateArray<Vector4>(32 * 32, pinned: true);
        await Expect.FailReasonAsync(Encoded(program, baking), MetalReason.Invalid);
        await program.Bake(baking).RunAsync(token);
        target.Texture.ReplaceRegion(MTLRegion.Create2D(0, 0, 32, 32), 0, Marshal.UnsafeAddrOfPinnedArrayElement(written, 0), 32 * 16);

        await Encoded(program, baking).RunAsync(token);

        target.Texture.GetBytes(Marshal.UnsafeAddrOfPinnedArrayElement(written, 0), 32 * 16, MTLRegion.Create2D(0, 0, 32, 32), 0);
        Assert.All(written, static value => Expect.Close(new Vector4(0.5f, 0.25f, 0.125f, 0.375f), value, 1e-5));
    }

    private IO<Unit> Encoded(MaterialProgram program, MaterialBaking baking)
        => (from command in use(IO.lift(() => Optional(_renderer.Queue.CommandBuffer()).ToFin(Fault.Of(MetalReason.Refused, nameof(_renderer.Queue)))))
            from encoded in program.Encode(command, baking)
            from submission in Submission.Of(command)
            from completed in submission.Completed
            select completed).Bracket();

    [Fact]
    public async Task ControlsOutsideTheirLimitsAreRefusedByName() {
        Fault<MetalReason> refused = await Expect.FailReasonAsync(MaterialProgram.Compiled(_library, _renderer.Textures, MaterialSurface.Of(s_authored with { ior = 9f })), MetalReason.Invalid);

        Assert.Contains(nameof(material_texture.ior), $"{refused.Inner}", StringComparison.Ordinal);
    }
}
