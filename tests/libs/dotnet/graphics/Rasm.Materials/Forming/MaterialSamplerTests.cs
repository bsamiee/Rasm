using System.Numerics;
using System.Runtime.Intrinsics;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Materials.Designs;
using Rasm.Materials.Forming;
using Xunit;

namespace Rasm.Materials.Tests.Forming;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MaterialSamplerTests : IDisposable {
    private const float Texel = 0.001f;

    private static readonly PixelExtent s_view = PixelExtent.Validated(32, 16).ThrowIfFail();
    private static readonly MaterialDomain.Tile s_wall = new(s_view) { Width = UnitsNet.Length.FromMeters(Texel * s_view.Width), Edges = (WrapMode.Clamp, WrapMode.Clamp) };

    private readonly MaterialLibrary _library = MaterialLibrary.Open().Run();

    public void Dispose() => _library.Dispose();

    [Fact]
    public async Task AViewShowsTheDesignAtItsPointsAndThenTheEditItFollows() {
        CancellationToken token = TestContext.Current.CancellationToken;
        using MaterialProgram program = await _library.Compile(Even(roughness: 0.25f)).RunAsync(token);
        using MaterialSampler sampler = await program.Sampler(s_wall).RunAsync(token);
        using SurfaceTexture places = await Filled(static index => new Vector4(((index % s_view.Width) + 0.5f) * Texel, ((index / s_view.Width) + 0.5f) * Texel, 0f, 1f)).RunAsync(token);
        using SurfaceTexture steps = await Filled(static _ => new Vector4(Texel, 0f, 0f, Texel)).RunAsync(token);
        using SurfaceTexture target = await _library.Texture(s_view, lanes: 1).RunAsync(token);
        MaterialPoints points = new(places, steps) { Contents = 1ul };
        Seq<MaterialPlane> planes = [new(target, MaterialPlane.Every(material_property.specular_roughness))];

        MaterialView first = await sampler.Write(points, planes).RunAsync(token);
        Option<MaterialView> second = await sampler.Follow(Even(roughness: 0.75f), points, planes).RunAsync(token);

        Assert.Equal((0.25f, Some(0.75f)), (first.Mean.surface.roughness, second.Map(static view => view.Mean.surface.roughness)));
        Assert.Equal(0.75f, target.Texels<float>()[9, 21]);
    }

    private MaterialDesign Even(float roughness)
        => MaterialDesign.Of("sheet", new material_texture { color = Vector128.Create(0.5f, 0.25f, 0.125f, 1f), ior = 1.5f, roughness = roughness }, _library).ThrowIfFail();

    private IO<SurfaceTexture> Filled(Func<int, Vector4> texel)
        => _library.Texture(new PixelFrame(default, s_view, s_view, new PixelContent.Values(), static _ => { }).Sampled(new PixelContent.Values(), texel));
}
