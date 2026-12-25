using System.Numerics;
using System.Runtime.Intrinsics;
using Metal;
using Rasm.Imaging.Materials;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Testing;
using UnitsNet;
using Xunit;

namespace Rasm.Metal.Materials.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MaterialProgramTests : IDisposable {
    private static readonly material_texture s_authored = new() {
        color = Vector128.Create(0.5f, 0.25f, 0.125f, 1f), normal = Vector3.UnitZ, metalness = 0.375f, roughness = 0.25f, ior = 1.75f, film = 0.5f, film_ior = 1.375f,
    };

    private readonly IMTLDevice _device = Assert.IsType<IMTLDevice>(MTLDevice.SystemDefault, exactMatch: false);
    private readonly MaterialLibrary _library;

    public MaterialProgramTests() => _library = MaterialLibrary.Open(_device).ThrowIfFail();

    public void Dispose() {
        _library.Dispose();
        PassEncoder.DisposeCached(_device);
    }

    [Fact]
    public void EveryStageRecordHasTheLayoutItsShaderReads()
        => Assert.All(MaterialListing.Current.Stages, stage =>
            _library.Layout(Assert.IsType<Type>(typeof(material_texel).Assembly.GetType($"{typeof(material_texel).Namespace}.{stage.Name}"), exactMatch: false)).ThrowIfFail());

    [Fact]
    public async Task AuthoredAndPictureDrivenControlsReachTheBakedAndSampledSurface() {
        PixelFrame picture = PixelFrame.Row([new Vector4(0.5f), new Vector4(0.5f)], new PixelContent.Values()).ThrowIfFail();
        MaterialSurface surface = MaterialSurface.Of(s_authored, MaterialSurface.Vary(
            static (ref material_texture stage) => ref stage.roughness, new(0.25f), new(0.75f), new material_field { kind = material_field_kind.image, scale = 1f }, picture));
        CancellationToken token = TestContext.Current.CancellationToken;
        PassEncoder encoder = await PassEncoder.For(_device).RunAsync(token);
        using MaterialProgram program = await MaterialProgram.Compiled(_library, encoder.Textures, surface).RunAsync(token);
        MaterialMaps maps = await program.Read(encoder,
            new MaterialBaking(new material_domain { width = 8, height = 4, placement = new() { texel = 0.001f } }),
            [material_property.conductor, material_property.roughness, material_property.ior, material_property.film_thickness, material_property.film_ior]).RunAsync(token);
        ImmutableArray<Vector4> sampled = await program.Sample(material_property.conductor, new[] { Vector3.Zero, Vector3.One }, Length.FromMillimeters(1)).RunAsync(token);
        metal_surface_properties baked = maps.Sample(new(5, 2)).IfNone(static () => throw new InvalidOperationException(nameof(MaterialMaps.Sample))).surface;

        Expect.Close([0.375f, 0.5f, 1.75f, 0.5f, 1.375f], [baked.conductor[3], baked.roughness, baked.ior, baked.film_thickness, baked.film_ior], 1e-5f);
        Assert.All(sampled, static value => Expect.Close(new Vector4(0.5f, 0.25f, 0.125f, 0.375f), value, 1e-5));
    }

    [Fact]
    public async Task ControlsOutsideTheirLimitsAreRefusedByName() {
        PassEncoder encoder = await PassEncoder.For(_device).RunAsync(TestContext.Current.CancellationToken);
        Fault<MetalReason> refused = await Expect.FailReasonAsync(MaterialProgram.Compiled(_library, encoder.Textures, MaterialSurface.Of(s_authored with { ior = 9f })), MetalReason.Refused);

        Assert.Contains(nameof(material_texture.ior), $"{refused.Inner}", StringComparison.Ordinal);
    }
}
