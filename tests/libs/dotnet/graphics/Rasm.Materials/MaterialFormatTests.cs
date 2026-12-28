using System.Drawing;
using System.Numerics;
using System.Runtime.InteropServices;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Xml.Linq;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Materials.Interchange;
using Rasm.Materials.Maps;
using Rasm.Testing;
using Xunit;

namespace Rasm.Materials.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MaterialFormatTests(Fixtures fixtures) {
    private const float Relief = 0.02f;
    private static readonly PixelExtent s_size = PixelExtent.Validated(64, 64).ThrowIfFail();
    private static readonly PixelContent s_colors = new PixelContent.Colors(AlphaConvention.Straight, ColorEncoding.Srgb);

    private static PixelFrame Row(params ReadOnlySpan<Vector4> texels) => PixelFrame.Row(texels, new PixelContent.Values()).ThrowIfFail();

    private static material_texel Sampled(MaterialMaps maps, int x, int y = 0) => maps.Sample(new(x, y)).IfNone(static () => throw new InvalidOperationException(nameof(MaterialMaps.Sample)));

    private static async Task<MaterialImport> OpenedAsync(MaterialFormat format, string path) => Assert.Single(await format.Read(path).RunAsync(TestContext.Current.CancellationToken));

    private async Task<MaterialImport> ReturnedAsync(MaterialFormat format, MaterialMaps maps, string file) {
        string path = await fixtures.PathAsync(file);
        _ = await format.Write(maps, path).RunAsync(TestContext.Current.CancellationToken);
        return await OpenedAsync(format, path);
    }

    private async Task<string> FolderAsync(params (string Name, PixelContent Content, Func<int, int, Vector4> Value)[] pictures) {
        string folder = Directory.CreateDirectory(await fixtures.PathAsync("downloaded")).FullName;
        foreach ((string name, PixelContent content, Func<int, int, Vector4> value) in pictures) {
            PixelFrame picture = new(default, s_size, s_size, content, block => {
                Span<Vector4> texels = MemoryMarshal.Cast<float, Vector4>(block);
                for (int index = 0; index < texels.Length; index++)
                    texels[index] = value(index % s_size.Width, index / s_size.Width);
            });
            await using FileStream stream = File.Create(Path.Join(folder, $"{name}.png"));
            await new ImageFile.Png(picture, OutputDepth.UInt8, Alpha: content == s_colors).Write(FileMetadata.Empty, stream).RunAsync(TestContext.Current.CancellationToken);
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

    [Fact]
    public async Task ABrickSwappedOnAWallKeptUncompressedChangesItsOwnBytesAlone() {
        MaterialExr format = new() { Compression = ExrCompression.Uncompressed };
        (Rectangle whole, Rectangle brick) = (new(0, 0, s_size.Width, s_size.Height), new(16, 8, 8, 4));
        string path = await fixtures.PathAsync("wall.exr");
        _ = await format.Write(Formed(whole, 1f), path).RunAsync(TestContext.Current.CancellationToken);
        byte[] first = await File.ReadAllBytesAsync(path, TestContext.Current.CancellationToken);
        MaterialMaps kept = (await OpenedAsync(format, path)).Maps;
        _ = await format.Write(kept.With(Formed(brick, 8f)).ThrowIfFail(), path).RunAsync(TestContext.Current.CancellationToken);
        byte[] second = await File.ReadAllBytesAsync(path, TestContext.Current.CancellationToken);
        MaterialMaps returned = (await OpenedAsync(format, path)).Maps;

        Assert.All(Enumerable.Range(0, s_size.Width * s_size.Height).Select(static index => new Point(index % s_size.Width, index / s_size.Width)), texel => {
            Assert.Equal(Height(texel) * (brick.Contains(texel) ? 8f : 1f), Sampled(returned, texel.X, texel.Y).height);
            Assert.Equal(Height(texel), Sampled(kept, texel.X, texel.Y).height);
        });
        Assert.Equal((0f, 8f * Height(new(23, 11))), (returned.Range(material_property.height).Least.X, returned.Range(material_property.height).Most.X));
        Assert.Equal(first.Length, second.Length);
        Assert.InRange(first.Zip(second).Count(static pair => pair.First != pair.Second), 1, (brick.Width * brick.Height * sizeof(float)) + (2 * 16));

        static float Height(Point texel) => (texel.X + (64 * texel.Y)) / 1_024f;

        static MaterialMaps Formed(Rectangle window, float raised) => MaterialMaps.Of(s_size, window, [material_property.height, material_property.specular_roughness], index => {
            Point texel = new(window.X + (index % window.Width), window.Y + (index / window.Width));
            return material_texel.Unformed.With(material_property.height, [raised * Height(texel)]).With(material_property.specular_roughness, [texel.X / 64f]);
        }).ThrowIfFail();
    }

    [Theory]
    [InlineData("unheard_of", 1f)]
    [InlineData("specular_roughness", 0.5f, 0.5f)]
    [InlineData("specular_roughness", 7f)]
    public async Task ATexelAttributeOutsideItsListingIsRefused(string name, params float[] lanes) {
        string path = await fixtures.PathAsync("refused.exr");
        ImageFile.Exr file = new MaterialExr().Image(MaterialMaps.Of(MaterialValues.Empty, [PropertyPlane.Of(material_property.height, Row(Vector4.One))]).ThrowIfFail()).ThrowIfFail();
        await using (FileStream stream = File.Create(path))
            await (file with { Fields = file.Fields.SetItem("material:texel", new JsonObject { [name] = JsonSerializer.SerializeToNode(lanes) }.ToJsonString()) })
                .Write(FileMetadata.Empty, stream).RunAsync(TestContext.Current.CancellationToken);

        Assert.NotEmpty((await new MaterialExr().Read(path).RequireFailureAsync()).Faults<ImagingReason>());
    }

    // --- [TEXTURES]

    [Fact]
    public async Task ADownloadedFolderOfNoKnownProfileReturnsWholeThroughMaterialX() {
        string folder = await FolderAsync(
            ("OldBrick_Diff", s_colors, static (_, _) => new(188f / 255f, 188f / 255f, 188f / 255f, 1f)),
            ("OldBrick_Gls", new PixelContent.Values(), static (x, _) => new(x / 255f)),
            ("OldBrick_Nrm", new PixelContent.Values(), static (x, y) => new((Vector3.Normalize(new(-Slope(x, y), 1f)) + Vector3.One) / 2f, 1f)),
            ("OldBrick_Disp", new PixelContent.Values(), static (x, y) => new((Raised(x, y) / Relief + 1f) / 2f)));
        MaterialImport read = await OpenedAsync(new TextureSet(), folder);
        MaterialImport returned = await ReturnedAsync(new MaterialX(), read.Maps, "brick.mtlx");

        Assert.Equal(("OldBrick", Seq<string>(), Seq<string>()), (read.Name, read.Unread, returned.Unread));
        Assert.All(new[] { read, returned }, import => Assert.All(Enumerable.Range(0, s_size.Width), at => {
            (int x, int y) = (at, at * 5 % s_size.Height);
            (material_texel texel, Vector2 slope) = (Sampled(import.Maps, x, y), Slope(x, y));
            Expect.Close(new(0.5029f, 0.5029f, 0.5029f, 1f), texel.Values(material_property.color), 5e-3f);
            Expect.Close([1f - (x / 255f), slope.X, slope.Y, Raised(x, y) + Relief], [texel.surface.roughness, texel.slope.X, texel.slope.Y, texel.height], 1e-2f);
        }));
        Expect.Close([2f * Relief], [read.Maps.Range(material_property.height).Most.X], 0.05f * Relief);
    }

    [Fact]
    public async Task AFolderTellsWhenTheWidthOfItsReliefWasAssumed() {
        string folder = await FolderAsync(
            ("Brick_Normal", new PixelContent.Values(), static (x, y) => new((Vector3.Normalize(new(-Slope(x, y), 1f)) + Vector3.One) / 2f, 1f)),
            ("Brick_Height", new PixelContent.Values(), static (x, y) => new((Raised(x, y) / Relief + 1f) / 2f)));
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
    [InlineData("wall_arm_2k", "visibility", "joined_roughness", "base_metalness")]
    [InlineData("Wall_NormalDX", "geometry_normal.0", "-geometry_normal.1", "geometry_normal.2")]
    [InlineData("Wall_Glossiness", "-joined_roughness")]
    public async Task ATextureIsKnownByTheNameItsExporterGives(string name, params string[] lanes) {
        string folder = await FolderAsync((name, new PixelContent.Values(), static (_, _) => new(0.5f)));
        TextureMatch match = Assert.Single(await TextureSet.Match([.. Directory.EnumerateFiles(folder)]).RunAsync(TestContext.Current.CancellationToken));

        Assert.Equal(Some(toSeq(lanes).Map(static lane => TextureLane.Of(lane).ThrowIfFail()).Strict()), match.File.Map(static file => file.Channels));
    }

    [Fact]
    public async Task AWordEveryFileOfAMaterialSharesIsPartOfItsName() {
        string folder = await FolderAsync(
            ("rusty_metal_albedo", s_colors, static (_, _) => new(0.5f, 0.5f, 0.5f, 1f)), ("rusty_metal_roughness", new PixelContent.Values(), static (_, _) => new(0.5f)));
        Seq<TextureMatch> matches = await TextureSet.Match([.. Directory.EnumerateFiles(folder).Order(StringComparer.Ordinal)]).RunAsync(TestContext.Current.CancellationToken);

        Assert.Equal(Seq("rusty_metal", "rusty_metal"), matches.Map(static match => match.Material));
        Assert.Equal(Some(Seq(material_property.joined_roughness)), matches[1].File.Map(static file => file.Channels.Map(static lane => lane.Channel.Property)));
    }

    [Theory]
    [InlineData("gltf")]
    [InlineData("unreal")]
    [InlineData("unity")]
    [InlineData("separate")]
    public async Task ASetReturnsFromItsArchiveWhicheverProfilePacksIt(string profile) {
        MaterialMaps maps = MaterialMaps.Of(s_size, new(0, 0, s_size.Width, s_size.Height), [material_property.@base, material_property.specular_roughness, material_property.slope], static index => {
            (int x, int y) = (index % s_size.Width, index / s_size.Width);
            return material_texel.Unformed.With(material_property.@base, [x / 64f, y / 64f, 0.25f, 1f]).With(material_property.specular_roughness, [y / 64f])
                .With(material_property.slope, [Slope(x, y).X, Slope(x, y).Y]);
        }).ThrowIfFail();
        MaterialMaps returned = (await ReturnedAsync(new TextureSet { Profile = TextureProfile.Listed[profile] }, maps, "wall.zip")).Maps;

        Assert.All(Enumerable.Range(0, s_size.Width), at => {
            (material_texel expected, material_texel actual) = (Sampled(maps, at, 63 - at), Sampled(returned, at, 63 - at));
            Assert.All(new[] { material_property.color, material_property.specular_roughness, material_property.slope }, property =>
                Expect.Close(expected.Values(property), actual.Values(property), 1e-2f));
        });
    }

    [Fact]
    public async Task AReaderWithOneHighlightTakesTheHazeIntoItsRoughness() {
        MaterialMaps maps = MaterialMaps.Of(MaterialValues.Empty.With(material_property.specular_roughness, [0.1f]).With(material_property.haze, [1f, 1f, 1f, 0.5f])
            .With(material_property.haze_roughness, [0.6f])).ThrowIfFail();
        MaterialFormat[] single = [new TextureSet(), new MaterialX { Profile = TextureProfile.Unreal }];

        foreach (MaterialFormat format in single) {
            metal_surface_properties joined = Sampled((await ReturnedAsync(format, maps, $"steel{format.Extensions[0]}")).Maps, 0).surface;
            Expect.Close([0.5046f, 0f], [joined.roughness, joined.haze[3]], 5e-3f);
            Assert.Equal(Some(Fidelity.Approximated), format.Fidelity(maps).ThrowIfFail().Find(static row => row.Property is material_property.haze).Map(static row => row.Rule.Fidelity));
        }

        metal_surface_properties apart = Sampled((await ReturnedAsync(new MaterialX(), maps, "steel.mtlx")).Maps, 0).surface;
        Expect.Close([0.1f, 0.5f, 0.6f], [apart.roughness, apart.haze[3], apart.haze_roughness], 5e-3f);
    }

    [Fact]
    public async Task AReaderWithOneHighlightShowsTheFlashInsideABodyInItsColor() {
        MaterialMaps maps = MaterialMaps.Of(MaterialValues.Empty.With(material_property.@base, [0.5f, 0.5f, 0.5f, 1f]).With(material_property.specular_roughness, [0.1f])
            .With(material_property.haze, [1f, 0.5f, 0.25f, 0.4f]).With(material_property.haze_roughness, [0.6f]).With(material_property.haze_within, [1f])).ThrowIfFail();
        MaterialFormat[] single = [new TextureSet(), new MaterialX { Profile = TextureProfile.Unreal }];

        foreach (MaterialFormat format in single) {
            material_texel texel = Sampled((await ReturnedAsync(format, maps, $"maple{format.Extensions[0]}")).Maps, 0);
            Expect.Close(new(0.5f, 0.4f, 0.35f, 1f), texel.Values(material_property.color), 5e-3f);
            Expect.Close([0.1f, 0f], [texel.surface.roughness, texel.surface.haze[3]], 5e-3f);
        }

        MaterialMaps shared = MaterialMaps.Of(maps.Values.With(material_property.haze_within, [0.5f])).ThrowIfFail();
        material_texel apart = Sampled((await ReturnedAsync(new MaterialX(), shared, "maple.mtlx")).Maps, 0);
        Expect.Close(new(0.5f, 0.45f, 0.425f, 1f), apart.Values(material_property.color), 5e-3f);
        Expect.Close([0.1f, 0.2f, 0.6f, 0f], [apart.surface.roughness, apart.surface.haze[3], apart.surface.haze_roughness, apart.surface.haze_within], 5e-3f);
    }

    // --- [MATERIALX]

    [Fact]
    public void AFilmIsStatedInTheMicrometersOpenPbrDefinesAndNamesNoUnit() {
        MaterialMaps maps = MaterialMaps.Of(MaterialValues.Empty.With(material_property.thin_film_weight, [1f]).With(material_property.thin_film_thickness, [0.4f])).ThrowIfFail();
        XElement input = Assert.Single(new MaterialX().Document(maps, "film").ThrowIfFail().Graph.Descendants("input"), static input => (string?)input.Attribute("name") is "thin_film_thickness");

        Assert.Equal(("0.4", null), ((string?)input.Attribute("value"), (string?)input.Attribute("unit")));
    }

    [Fact]
    public void TheHeightOfABodyUnderACoatIsToldAsLeftOut() {
        MaterialMaps maps = MaterialMaps.Of(MaterialValues.Empty.With(material_property.coat, [1f, 1f, 1f, 1f]), [
            PropertyPlane.Of(material_property.height, Row(new(0f), new(0.001f))), PropertyPlane.Of(material_property.coat_height, Row(new(0.002f), new(0.003f))),
        ]).ThrowIfFail();
        Seq<PropertyFidelity> told = new MaterialX().Fidelity(maps).ThrowIfFail();

        Assert.Equal((Some(Fidelity.Dropped), Some(Fidelity.Kept)), (Of(material_property.height), Of(material_property.coat_height)));

        Option<Fidelity> Of(material_property property) => told.Find(row => row.Property == property).Map(static row => row.Rule.Fidelity);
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
