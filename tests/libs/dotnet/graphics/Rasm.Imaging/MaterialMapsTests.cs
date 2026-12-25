using System.Numerics;
using Rasm.Imaging.Files;
using Rasm.Imaging.Materials;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Testing;
using UnitsNet;
using Xunit;

namespace Rasm.Imaging.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MaterialMapsTests(Fixtures fixtures) {
    private static PixelFrame Row(params ReadOnlySpan<Vector4> texels) => PixelFrame.Row(texels, new PixelContent.Values()).ThrowIfFail();

    private static material_texel Sampled(MaterialMaps maps, int x) => maps.Sample(new(x, 0)).IfNone(static () => throw new InvalidOperationException(nameof(MaterialMaps.Sample)));

    private async Task<MaterialMaps> Returned(MaterialMaps maps, bool multipart) {
        string path = await fixtures.PathAsync("material.exr");
        CancellationToken token = TestContext.Current.CancellationToken;
        await using (FileStream stream = File.Create(path))
            await maps.Exr(multipart).Write(FileMetadata.Empty, stream).RunAsync(token);
        return await MaterialExr.Read(path).RunAsync(token);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task EveryPropertyOfEveryTexelReturnsFromItsFile(bool multipart) {
        static Vector4 Second(int index) => new Vector4(4f, 3f, 2f, 1f) / (index + 1);
        MaterialMaps maps = MaterialMaps.Of(material_texel.Unformed, toHashMap(material_texel.Stored.Map(static (channel, index) =>
            (channel.Property, Row(new Vector4(1f, 2f, 3f, 4f) * (index + 1), Second(index)))))).ThrowIfFail();
        material_texel texel = Sampled(await Returned(maps, multipart), 1);

        Assert.All(material_texel.Stored.Map(static (channel, index) => (channel, index)), row => {
            Vector4 actual = texel.Values(row.channel.Property);
            Assert.All(Enumerable.Range(0, row.channel.Lanes), lane => Assert.Equal(Second(row.index)[lane], actual[lane]));
        });
    }

    [Fact]
    public async Task PropertiesWithoutAMapReturnFromTheFileAsTheirUniformValue() {
        material_texel uniform = material_texel.Unformed.With(material_property.edge_tint, [0.95f, 0.75f, 0.5f]).With(material_property.haze, [0.25f])
            .With(material_property.coat, [0.75f, 0.5f, 0.25f, 0.5f]);
        MaterialMaps maps = MaterialMaps.Of(uniform, HashMap((material_property.roughness, Row(new Vector4(0.125f))), (material_property.height, Row(new Vector4(2f))))).ThrowIfFail();

        material_texel expected = uniform.With(material_property.roughness, [0.125f]).With(material_property.height, [2f]).With(material_property.coat_height, [2f]);
        material_texel texel = Sampled(await Returned(maps, multipart: false), 0);

        Assert.All(material_texel.Stored, channel => Assert.Equal(expected.Values(channel.Property), texel.Values(channel.Property)));
    }

    [Theory]
    [InlineData(0f, 0d)]
    [InlineData(0.5f, 30d)]
    [InlineData(0.875f, -75d)]
    public void AuthoredAnisotropyAndTangentReturnFromTheirSlopeMoment(float anisotropy, double degrees) {
        RoughnessLobe lobe = (material_texel.Unformed.surface with {
            coat_roughness = 0.25f, coat_anisotropy = metal_surface_properties.SlopeMoment(anisotropy, Angle.FromDegrees(degrees)),
        }).CoatLobe;

        Expect.Close([0.25f, anisotropy], [lobe.Roughness, lobe.Anisotropy], 1e-5f);
        Assert.Equal(anisotropy > 0f, lobe.Tangent.IsSome);
        lobe.Tangent.Iter(tangent => Assert.Equal(degrees, tangent.Degrees, 1e-3));
    }

    [Fact]
    public void MapsOfDifferentExtentsAreRefused()
        => Expect.FailedReason(MaterialMaps.Of(material_texel.Unformed, HashMap(
            (material_property.height, Row(Vector4.One)), (material_property.roughness, Row(Vector4.One, Vector4.One)))), ImagingReason.Mismatch);
}
