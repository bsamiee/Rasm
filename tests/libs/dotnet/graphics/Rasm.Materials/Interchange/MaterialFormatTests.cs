using System.Numerics;
using System.Runtime.InteropServices;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Xml.Linq;
using Rasm.Imaging;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Materials.Interchange;
using Rasm.Materials.Maps;
using Rasm.Testing;
using Xunit;

namespace Rasm.Materials.Tests.Interchange;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MaterialFormatTests(Fixtures fixtures) {
    private const float Relief = 0.02f;
    private static readonly PixelExtent s_size = PixelExtent.Validated(64, 64).ThrowIfFail();
    private static readonly MaterialMaps s_hazed = MaterialMaps.Of(MaterialValues.Empty.With(material_property.@base, [0.5f, 0.5f, 0.5f, 1f]).With(material_property.specular_roughness, [0.1f])
        .With(material_property.haze, [1f, 0.5f, 0.25f, 0.4f]).With(material_property.haze_roughness, [0.6f]).With(material_property.haze_within, [0.5f])).ThrowIfFail();

    private static PixelFrame Row(params ReadOnlySpan<Vector4> texels) => PixelFrame.Row(texels, new PixelContent.Values()).ThrowIfFail();

    private static material_texel Sampled(MaterialMaps maps, int x) => maps.Sample(new(x, 0)).IfNone(static () => throw new InvalidOperationException(nameof(MaterialMaps.Sample)));

    private static async Task<MaterialImport> OpenedAsync(MaterialFormat format, string path) => Assert.Single(await format.Read(path).RunAsync(TestContext.Current.CancellationToken));

    private async Task<MaterialImport> ReturnedAsync(MaterialFormat format, MaterialMaps maps, string file) {
        string path = await fixtures.PathAsync(file);
        _ = await format.Write(maps, path).RunAsync(TestContext.Current.CancellationToken);
        return await OpenedAsync(format, path);
    }

    private async Task<string> FolderAsync(params (string Name, Func<int, int, Vector4> Value)[] pictures) {
        string folder = Directory.CreateDirectory(await fixtures.PathAsync("downloaded")).FullName;
        foreach ((string name, Func<int, int, Vector4> value) in pictures) {
            PixelFrame picture = new(default, s_size, s_size, new PixelContent.Values(), block => {
                Span<Vector4> texels = MemoryMarshal.Cast<float, Vector4>(block);
                for (int index = 0; index < texels.Length; index++)
                    texels[index] = value(index % s_size.Width, index / s_size.Width);
            });
            await using FileStream stream = File.Create(Path.Join(folder, $"{name}.png"));
            await new PictureFile.Raster(picture, ImageFormat.Png, OutputDepth.UInt8) { Alpha = false }.Write(FileMetadata.Empty, stream).RunAsync(TestContext.Current.CancellationToken);
        }

        return folder;
    }

    private static float Turn(int at) => float.Tau * at / s_size.Width;

    private static float Raised(int x, int y) => Relief * float.Sin(Turn(x)) * float.Sin(Turn(y));

    private static Vector2 Slope(int x, int y) => Relief * float.Tau * new Vector2(float.Cos(Turn(x)) * float.Sin(Turn(y)), float.Sin(Turn(x)) * float.Cos(Turn(y)));

    // --- [EXR]

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task EveryPropertyOfEveryTexelReturnsFromItsExr(bool multipart) {
        static Vector4 Second(int index) => new Vector4(4f, 3f, 2f, 1f) / (index + 1);
        MaterialMaps maps = MaterialMaps.Of(MaterialValues.Empty, material_texel.Stored.Map(static (channel, index) =>
            PropertyPlane.Of(channel.Property, Row(new Vector4(1f, 2f, 3f, 4f) * (index + 1), Second(index))))).ThrowIfFail();
        material_texel texel = Sampled((await ReturnedAsync(new MaterialExr { Multipart = multipart }, maps, "material.exr")).Maps, 1);

        Assert.All(material_texel.Stored.Map(static (channel, index) => (channel, index)), row => {
            Vector4 actual = texel.Values(row.channel.Property);
            Assert.All(Enumerable.Range(0, row.channel.Lanes), lane => Assert.Equal(Second(row.index)[lane], actual[lane]));
        });
    }

    [Fact]
    public async Task PropertiesWithoutAMapReturnFromTheExrAsTheirUniformValue() {
        material_texel uniform = material_texel.Unformed.With(material_property.edge_tint, [0.95f, 0.75f, 0.5f]).With(material_property.haze, [1f, 0.5f, 0.25f, 0.25f])
            .With(material_property.coat, [0.75f, 0.5f, 0.25f, 0.5f]);
        MaterialMaps maps = MaterialMaps.Of(MaterialValues.Of(uniform), [
            PropertyPlane.Of(material_property.specular_roughness, Row(new Vector4(0.125f))), PropertyPlane.Of(material_property.height, Row(new Vector4(2f))),
        ]).ThrowIfFail();

        material_texel expected = uniform.With(material_property.specular_roughness, [0.125f]).With(material_property.height, [2f]).With(material_property.coat_height, [2f]);
        material_texel texel = Sampled((await ReturnedAsync(new MaterialExr(), maps, "material.exr")).Maps, 0);

        Assert.All(material_texel.Stored, channel => Assert.Equal(expected.Values(channel.Property), texel.Values(channel.Property)));
    }

    [Theory]
    [InlineData("unheard_of", 1f)]
    [InlineData("specular_roughness", 0.5f, 0.5f)]
    [InlineData("specular_roughness", 7f)]
    public async Task ATexelAttributeOutsideItsListingIsRefused(string name, params float[] lanes) {
        string path = await fixtures.PathAsync("refused.exr");
        PictureFile.Exr file = new MaterialExr().Image(MaterialMaps.Of(MaterialValues.Empty, [PropertyPlane.Of(material_property.height, Row(Vector4.One))]).ThrowIfFail()).ThrowIfFail();
        await using (FileStream stream = File.Create(path))
            await (file with { Fields = file.Fields.SetItem("material:texel", new JsonObject { [name] = JsonSerializer.SerializeToNode(lanes) }.ToJsonString()) })
                .Write(FileMetadata.Empty, stream).RunAsync(TestContext.Current.CancellationToken);

        Assert.NotEmpty((await new MaterialExr().Read(path).RequireFailureAsync()).Faults<ImagingReason>());
    }

    // --- [TEXTURES]

    [Fact]
    public async Task AFolderTellsWhenTheWidthOfItsReliefWasAssumed() {
        string folder = await FolderAsync(
            ("Brick_Normal", static (x, y) => new((Vector3.Normalize(new(-Slope(x, y), 1f)) + Vector3.One) / 2f, 1f)),
            ("Brick_Height", static (x, y) => new((Raised(x, y) / Relief + 1f) / 2f)));
        MaterialImport assumed = await OpenedAsync(new TextureSet(), folder);
        MaterialImport stated = await OpenedAsync(new TextureSet { Width = UnitsNet.Length.FromMeters(2d) }, folder);

        Assert.Equal((Some(UnitsNet.Length.FromMeters(1d)), Option<UnitsNet.Length>.None), (assumed.AssumedWidth, stated.AssumedWidth));
        Expect.Close([2f * Relief, 4f * Relief], [assumed.Maps.Range(material_property.height).Most.X, stated.Maps.Range(material_property.height).Most.X], 0.1f * Relief);
    }

    [Theory]
    [InlineData("Wall_BaseMap", "color.0", "color.1", "color.2")]
    [InlineData("Wall_MaskMap", "base_metalness", "visibility", "wear", "-joined_roughness")]
    [InlineData("Wall_AlbedoTransparency", "color.0", "color.1", "color.2", "geometry_opacity")]
    [InlineData("T_Wall_ORM", "visibility", "joined_roughness", "base_metalness")]
    [InlineData("Wall_NormalDX", "geometry_normal.0", "-geometry_normal.1", "geometry_normal.2")]
    [InlineData("Wall_Glossiness", "-joined_roughness")]
    public async Task ATextureIsKnownByTheNameItsExporterGives(string name, params string[] lanes) {
        string folder = await FolderAsync((name, static (_, _) => new(0.5f)));
        TextureMatch match = Assert.Single(await TextureSet.Match([.. Directory.EnumerateFiles(folder)]).RunAsync(TestContext.Current.CancellationToken));

        Assert.Equal(Some(toSeq(lanes).Map(static lane => TextureLane.Of(lane).ThrowIfFail()).Strict()), match.File.Map(static file => file.Channels));
    }

    [Fact]
    public async Task AReaderWithOneHighlightTakesTheHazeOfAFaceIntoItsRoughnessAndOfABodyIntoItsColor() {
        foreach (MaterialFormat format in new MaterialFormat[] { new TextureSet(), new MaterialX { Profile = TextureProfile.Unreal } }) {
            material_texel texel = Sampled((await ReturnedAsync(format, s_hazed, $"steel{format.Extensions[0]}")).Maps, 0);
            Expect.Close(new(0.5f, 0.45f, 0.425f, 1f), texel.Values(material_property.color), 5e-3f);
            Expect.Close([0.3512f, 0f], [texel.surface.roughness, texel.surface.haze[3]], 5e-3f);
        }
    }

    [Fact]
    public async Task AReaderWithTwoHighlightsKeepsTheHazeOfTheFaceApart() {
        foreach (MaterialFormat format in new MaterialFormat[] { new MaterialX(), new UsdMaterials() }) {
            material_texel texel = Sampled((await ReturnedAsync(format, s_hazed, $"maple{format.Extensions[0]}")).Maps, 0);
            Expect.Close(new(0.5f, 0.45f, 0.425f, 1f), texel.Values(material_property.color), 5e-3f);
            Expect.Close([0.1f, 0.2f, 0.6f, 0f], [texel.surface.roughness, texel.surface.haze[3], texel.surface.haze_roughness, texel.surface.haze_within], 5e-3f);
        }
    }

    // --- [MATERIALX]

    [Fact]
    public void AFilmIsStatedInTheMicrometersOpenPbrDefinesAndNamesNoUnit() {
        MaterialMaps maps = MaterialMaps.Of(MaterialValues.Empty.With(material_property.thin_film_weight, [1f]).With(material_property.thin_film_thickness, [0.4f])).ThrowIfFail();
        XElement input = Assert.Single(new MaterialX().Document(maps, "film").ThrowIfFail().Graph.Descendants("input"), static input => (string?)input.Attribute("name") is "thin_film_thickness");

        Assert.Equal(("0.4", null), ((string?)input.Attribute("value"), (string?)input.Attribute("unit")));
    }

    [Fact]
    public async Task ADocumentOfStandardSurfaceOpensAsAMaterial() {
        XDocument document = XDocument.Parse("""
            <materialx version="1.38">
              <standard_surface name="SR_gold" type="surfaceshader">
                <input name="base" type="float" value="1.0" />
                <input name="base_color" type="color3" value="0.5, 0.25, 0.125" />
                <input name="metalness" type="float" value="1.0" />
                <input name="specular_roughness" type="float" value="0.3" />
              </standard_surface>
              <surfacematerial name="Gold" type="material">
                <input name="surfaceshader" type="surfaceshader" nodename="SR_gold" />
              </surfacematerial>
            </materialx>
            """);
        MaterialImport import = Assert.Single(await MaterialX.Read(document, static file => IO.fail<PixelFrame>(Errors.ParseError(file))).RunAsync(TestContext.Current.CancellationToken));
        material_texel texel = Sampled(import.Maps, 0);

        Assert.Equal("Gold", import.Name);
        Expect.Close(new(0.5f, 0.25f, 0.125f, 1f), texel.Values(material_property.color), 1e-5f);
        Expect.Close([1f, 0.3f], [texel.surface.conductor[3], texel.surface.roughness], 1e-5f);
    }
}
