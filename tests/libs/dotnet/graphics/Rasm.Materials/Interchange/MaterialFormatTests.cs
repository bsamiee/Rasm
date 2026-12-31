using System.Globalization;
using System.Numerics;
using System.Runtime.InteropServices;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Xml.Linq;
using Rasm.Imaging;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Materials.Interchange;
using Rasm.Materials.Maps;
using Rasm.Testing;
using Xunit;

namespace Rasm.Materials.Tests.Interchange;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MaterialFormatTests(Fixtures fixtures) {
    private const float Relief = 0.02f;
    private static readonly PixelExtent s_size = PixelExtent.Validated(64, 64).ThrowIfFail();
    private static readonly MaterialMaps s_hazed = MaterialMaps.Of(MaterialValues.Empty.With(MaterialProperty.Base, [0.5f, 0.5f, 0.5f, 1f]).With(MaterialProperty.SpecularRoughness, [0.1f])
        .With(MaterialProperty.Haze, [1f, 0.5f, 0.25f, 0.4f]).With(MaterialProperty.HazeRoughness, [0.6f]).With(MaterialProperty.HazeWithin, [0.5f])).ThrowIfFail();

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

    private static MaterialMaps Pair(Seq<MaterialProperty> properties, Func<int, material_texel> texel)
        => MaterialMaps.Of(PixelExtent.Validated(2, 1).ThrowIfFail(), new(0, 0, 2, 1), properties, texel).ThrowIfFail();

    private static TextureFile Laid(string suffix, params ReadOnlySpan<TextureLane> lanes) => new(suffix, toSeq(lanes.ToArray())) { Depth = OutputDepth.UInt16 };

    private async Task<Seq<TextureMatch>> MatchedAsync(TextureSet set, MaterialMaps maps)
        => await TextureSet.Match(await set.Write(maps, await fixtures.PathAsync("oak")).RunAsync(TestContext.Current.CancellationToken)).RunAsync(TestContext.Current.CancellationToken);

    private static async Task<material_texel[]> ReadBothWaysAsync(Seq<TextureMatch> matches) {
        CancellationToken token = TestContext.Current.CancellationToken;
        MaterialMaps[] orders = [Assert.Single(await new TextureSet().Read(matches).RunAsync(token)).Maps, Assert.Single(await new TextureSet().Read(matches.Rev()).RunAsync(token)).Maps];
        return [.. orders.SelectMany(static maps => new[] { Sampled(maps, 0), Sampled(maps, 1) })];
    }

    private async Task<(TextureMatch Match, shading_surface_properties Surface)> TaggedAsync(string name, string layout) {
        string path = await fixtures.PathAsync($"{name}.png");
        await using (FileStream stream = File.Create(path))
            await new PictureFile.Raster(Row(new Vector4(0.5f, 0.5f, 0.5f, 0.25f)), ImageFormat.Png, OutputDepth.UInt8) { Alpha = true }
                .Write(FileMetadata.Empty with { Fields = Map(("material:texture", layout)) }, stream).RunAsync(TestContext.Current.CancellationToken);
        TextureMatch match = Assert.Single(await TextureSet.Match([path]).RunAsync(TestContext.Current.CancellationToken));
        return (match, Sampled(Assert.Single(await new TextureSet().Read([match]).RunAsync(TestContext.Current.CancellationToken)).Maps, 0).surface);
    }

    private static float Turn(int at) => float.Tau * at / s_size.Width;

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
        material_texel uniform = material_texel.Unformed.With(MaterialProperty.EdgeTint, [0.95f, 0.75f, 0.5f]).With(MaterialProperty.Haze, [1f, 0.5f, 0.25f, 0.25f])
            .With(MaterialProperty.Coat, [0.75f, 0.5f, 0.25f, 0.5f]);
        MaterialMaps maps = MaterialMaps.Of(MaterialValues.Of(uniform), [
            PropertyPlane.Of(MaterialProperty.SpecularRoughness, Row(new Vector4(0.125f))), PropertyPlane.Of(MaterialProperty.Height, Row(new Vector4(2f))),
        ]).ThrowIfFail();

        material_texel expected = uniform.With(MaterialProperty.SpecularRoughness, [0.125f]).With(MaterialProperty.Height, [2f]).With(MaterialProperty.CoatHeight, [2f]);
        material_texel texel = Sampled((await ReturnedAsync(new MaterialExr(), maps, "material.exr")).Maps, 0);

        Assert.All(material_texel.Stored, channel => Assert.Equal(expected.Values(channel.Property), texel.Values(channel.Property)));
    }

    [Theory]
    [InlineData("unheard_of", 1f)]
    [InlineData("specular_roughness", 0.5f, 0.5f)]
    [InlineData("specular_roughness", 7f)]
    public async Task ATexelAttributeOutsideItsListingIsRefused(string name, params float[] lanes) {
        string path = await fixtures.PathAsync("refused.exr");
        PictureFile.Exr file = new MaterialExr().Image(MaterialMaps.Of(MaterialValues.Empty, [PropertyPlane.Of(MaterialProperty.Height, Row(Vector4.One))]).ThrowIfFail()).ThrowIfFail();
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
            ("Brick_Height", static (x, y) => new((float.Sin(Turn(x)) * float.Sin(Turn(y)) + 1f) / 2f)));
        MaterialImport assumed = await OpenedAsync(new TextureSet(), folder);
        MaterialImport stated = await OpenedAsync(new TextureSet { Width = UnitsNet.Length.FromMeters(2d) }, folder);

        Assert.Equal((Some(UnitsNet.Length.FromMeters(1d)), Option<UnitsNet.Length>.None), (assumed.AssumedWidth, stated.AssumedWidth));
        Expect.Close([2f * Relief, 4f * Relief], [assumed.Maps.Range(MaterialProperty.Height).Most.X, stated.Maps.Range(MaterialProperty.Height).Most.X], 0.1f * Relief);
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

        Assert.Equal(Some(toSeq(lanes).Map(static lane => TextureLane.Of(lane).ThrowIfFail()).Strict()), match.Format.Map(static file => file.Channels));
    }

    [Fact]
    public async Task AReaderWithOneHighlightTakesTheHazeOfAFaceIntoItsRoughnessAndOfABodyIntoItsColor() {
        foreach (MaterialFormat format in new MaterialFormat[] { new TextureSet(), new MaterialX { Textures = TextureSet.Unreal } }) {
            material_texel texel = Sampled((await ReturnedAsync(format, s_hazed, $"steel{format.Extensions[0]}")).Maps, 0);
            Expect.Close(new(0.5f, 0.45f, 0.425f, 1f), texel.Values(MaterialProperty.Color), 5e-3f);
            Expect.Close([0.3512f, 0f], [texel.surface.roughness, texel.surface.haze[3]], 5e-3f);
        }
    }

    [Fact]
    public async Task AReaderWithTwoHighlightsKeepsTheHazeOfTheFaceApart() {
        foreach (MaterialFormat format in new MaterialFormat[] { new MaterialX(), new UsdMaterials() }) {
            material_texel texel = Sampled((await ReturnedAsync(format, s_hazed, $"maple{format.Extensions[0]}")).Maps, 0);
            Expect.Close(new(0.5f, 0.45f, 0.425f, 1f), texel.Values(MaterialProperty.Color), 5e-3f);
            Expect.Close([0.1f, 0.2f, 0.6f, 0f], [texel.surface.roughness, texel.surface.haze[3], texel.surface.haze_roughness, texel.surface.haze_within], 5e-3f);
        }
    }

    // --- [LANES]

    [Fact]
    public async Task ADirectRedAndASharedRedEachReachTheirOwnSurface() {
        MaterialMaps maps = Pair([MaterialProperty.Base, MaterialProperty.Conductor], static x => material_texel.Unformed
            .With(MaterialProperty.Base, [0.2f + 0.1f * x, 0.4f + 0.1f * x, 0.6f + 0.1f * x, 1f]).With(MaterialProperty.Conductor, [0.8f - 0.2f * x, 0.4f + 0.1f * x, 0.6f + 0.1f * x, 1f]));
        TextureSet split = new("split", [
            Laid("own", new TextureLane(MaterialProperty.Base)), Laid("red", new TextureLane(MaterialProperty.Color)),
            Laid("cool", new TextureLane(MaterialProperty.Color, 1), new TextureLane(MaterialProperty.Color, 2)),
        ]);

        Assert.All(await ReadBothWaysAsync(await MatchedAsync(split, maps)), static (texel, at) => {
            float step = 0.1f * (at % 2);
            Expect.Close(new(0.2f + step, 0.4f + step, 0.6f + step, 1f), texel.Values(MaterialProperty.Base), 2e-3f);
            Expect.Close(new(0.8f - 2f * step, 0.4f + step, 0.6f + step, 1f), texel.Values(MaterialProperty.Conductor), 2e-3f);
        });
    }

    [Fact]
    public async Task AColorPictureOfFewLanesRepeatsItsLastWithoutClaimingIt() {
        MaterialMaps maps = Pair([MaterialProperty.Base, MaterialProperty.Coat], static x => material_texel.Unformed
            .With(MaterialProperty.Base, [0.2f + 0.1f * x, 0.4f + 0.2f * x, 0.6f + 0.1f * x, 1f]).With(MaterialProperty.Coat, [0.3f + 0.4f * x, 1f, 1f, 0.5f]));
        foreach (OutputDepth depth in new[] { OutputDepth.UInt8, OutputDepth.UInt16 }) {
            TextureSet layout = new("few", [
                Laid("one", new TextureLane(MaterialProperty.Coat)) with { Color = true, Depth = depth },
                Laid("two", new TextureLane(MaterialProperty.Base), new TextureLane(MaterialProperty.Base, 1)) with { Color = true, Depth = depth },
                Laid("blue", new TextureLane(MaterialProperty.Base, 2)),
            ]);
            Seq<TextureMatch> matches = await MatchedAsync(layout, maps);
            Vector4[] shown = await Task.WhenAll(layout.Textures.Filter(static file => file.Color).Map(async color =>
                (await Assert.Single(matches, match => match.Format.Exists(file => string.Equals(file.Suffix, color.Suffix, StringComparison.Ordinal))).Opened
                    .RunAsync(TestContext.Current.CancellationToken)).Values[0]));

            Assert.Equal([1, 1, 2], matches.Map(static match => match.Lanes.Count).Order());
            Expect.Close([0.3f, 0.3f, 0.3f, 0.2f, 0.4f, 0.4f], [shown[0].X, shown[0].Y, shown[0].Z, shown[1].X, shown[1].Y, shown[1].Z], 5e-3f);
            Assert.All(await ReadBothWaysAsync(matches), static (texel, at) => {
                int x = at % 2;
                Expect.Close(new(0.2f + 0.1f * x, 0.4f + 0.2f * x, 0.6f + 0.1f * x, 1f), texel.Values(MaterialProperty.Base), 5e-3f);
                Expect.Close(new(0.3f + 0.4f * x, 1f, 1f, 0.5f), texel.Values(MaterialProperty.Coat), 5e-3f);
            });
        }
    }

    [Fact]
    public void ASetWithoutRoomForItsLanesDepthOrNamesIsRefused() {
        TextureLane lane = new(MaterialProperty.Height);

        _ = Expect.FailedReason(new TextureSet("none", [Laid("a")]).Validated, ImagingReason.Unsupported);
        _ = Expect.FailedReason(new TextureSet("five", [Laid("a", lane, lane, lane, lane, lane)]).Validated, ImagingReason.Unsupported);
        _ = Expect.FailedReason(new TextureSet("floats", [Laid("a", lane) with { Depth = OutputDepth.Float32 }]).Validated, ImagingReason.Unsupported);
        _ = Expect.FailedReason(new TextureSet("twice", [Laid("a", lane), Laid("A", lane)]).Validated, ImagingReason.Repeated);
    }

    [Fact]
    public async Task OneLaneOfAPropertyJoinsWhatTheConstantsAndTheNormalSayOfTheRest() {
        Seq<MaterialProperty> stated = [MaterialProperty.Coat, MaterialProperty.Slope, MaterialProperty.Visibility, MaterialProperty.Coverage, MaterialProperty.GeometryOpacity];
        MaterialMaps maps = Pair(stated, static x => material_texel.Unformed
            .With(MaterialProperty.Coat, [0.2f, 0.3f + 0.2f * x, 0.6f, 0.4f]).With(MaterialProperty.Slope, [0.3f + 0.1f * x, 0.5f - 0.2f * x])
            .With(MaterialProperty.Visibility, [0f]).With(MaterialProperty.Coverage, [0.375f]).With(MaterialProperty.GeometryOpacity, [0.25f]));
        TextureSet parts = new("parts", [
            Laid("green", new TextureLane(MaterialProperty.Coat, 1)), Laid("shade", new TextureLane(MaterialProperty.Visibility)), Laid("lean", new TextureLane(MaterialProperty.Slope)),
            Laid("normal", new TextureLane(MaterialProperty.GeometryNormal), new TextureLane(MaterialProperty.GeometryNormal, 1, Inverted: true),
                new TextureLane(MaterialProperty.GeometryNormal, 2)),
        ]);

        Assert.All(await ReadBothWaysAsync(await MatchedAsync(parts, maps)), static (texel, at) => {
            int x = at % 2;
            Expect.Close(new(0.2f, 0.3f + 0.2f * x, 0.6f, 0.4f), texel.Values(MaterialProperty.Coat), 1e-3f);
            Expect.Close([0.3f + 0.1f * x, 0.5f - 0.2f * x, 0f, 0.375f, 0.25f], [texel.slope.X, texel.slope.Y, texel.visibility, texel.coverage, texel.surface.opacity], 1e-3f);
        });
    }

    [Fact]
    public async Task TheFinerOfTwoHeightsIsReadInItsOwnRange() {
        MaterialMaps maps = Pair([MaterialProperty.Base, MaterialProperty.Height], static x => material_texel.Unformed
            .With(MaterialProperty.Base, [0.5f, 0.25f + 0.5f * x, 0.5f, 1f]).With(MaterialProperty.Height, [0.0123f + 0.0122f * x]));
        TextureSet twice = new("twice", [
            Laid("mixed", new TextureLane(MaterialProperty.Base, 1), new TextureLane(MaterialProperty.Height) { Range = new LevelRange(-1f, 1f) }) with { Depth = OutputDepth.UInt8 },
            Laid("fine", new TextureLane(MaterialProperty.Height)),
        ]);

        Assert.All(await ReadBothWaysAsync(await MatchedAsync(twice, maps)), static (texel, at) => {
            Assert.Equal(0.0123f + 0.0122f * (at % 2), texel.height, 1e-6f);
            Assert.Equal(0.25f + 0.5f * (at % 2), texel.surface.@base[1], 5e-3f);
        });
    }

    [Fact]
    public async Task ALayoutStatesItsLanesAndABrokenOneLeavesThemToTheName() {
        (TextureMatch broken, shading_surface_properties inferred) = await TaggedAsync("Wall_BaseColor", "{ broken");
        (TextureMatch declared, shading_surface_properties stated) = await TaggedAsync("Wall_BaseColor",
            JsonSerializer.Serialize(Laid("gloss", new TextureLane(MaterialProperty.SpecularRoughness)), FormatListing.Json));
        MaterialMaps metal = Pair([MaterialProperty.Base, MaterialProperty.BaseMetalness], static x => material_texel.Unformed
            .With(MaterialProperty.Base, [0.2f + 0.1f * x, 0.4f, 0.6f, 1f]).With(MaterialProperty.BaseMetalness, [0.25f + 0.5f * x]));

        Assert.Equal((false, true), (broken.IsStated, declared.IsStated));
        Assert.Equal(Some("{ broken"), broken.Metadata.Fields.Find("material:texture"));
        Expect.Close([0.25f, 1f, 0.5f], [inferred.opacity, stated.opacity, stated.roughness], 5e-3f);
        Assert.All(await ReadBothWaysAsync(await MatchedAsync(new TextureSet("packed", [
            Laid("packed", [.. Enumerable.Range(0, 3).Select(static lane => new TextureLane(MaterialProperty.Base, lane)), new TextureLane(MaterialProperty.BaseMetalness)]) with { Color = true },
        ]), metal)), static (texel, at) => Expect.Close([0.25f + 0.5f * (at % 2), 1f], [texel.surface.conductor[3], texel.surface.opacity], 1e-3f));
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public void APictureOfOnePartOfACoatKeepsItWhereTheRestIsEven(bool even) {
        MaterialMaps maps = Pair([MaterialProperty.Coat], x => material_texel.Unformed.With(MaterialProperty.Coat, [1f, even ? 1f : 0.5f + 0.5f * x, 1f, 0.25f + 0.5f * x]));
        TextureFile tint = Laid("tint", [.. Enumerable.Range(0, 3).Select(static lane => new TextureLane(MaterialProperty.Coat, lane))]);
        TextureFile weight = Laid("weight", new TextureLane(MaterialProperty.Coat, 3));

        Assert.Equal([even ? Fidelity.Kept : Fidelity.Approximated, Fidelity.Approximated, Fidelity.Kept], Seq<Seq<TextureFile>>([weight], [tint], [tint, weight]).Map(files =>
            Assert.Single(new TextureSet("coat", files).Fidelity(maps).ThrowIfFail(), static row => row.Property is MaterialProperty.Coat).Fidelity));
    }

    // --- [MATERIALX]

    [Fact]
    public void AFilmIsStatedInTheMicrometersOpenPbrDefinesAndNamesNoUnit() {
        MaterialMaps maps = MaterialMaps.Of(MaterialValues.Empty.With(MaterialProperty.ThinFilmWeight, [1f]).With(MaterialProperty.ThinFilmThickness, [0.4f])).ThrowIfFail();
        XElement input = Assert.Single(new MaterialX().Document(maps, "film").ThrowIfFail().Graph.Descendants("input"), static input => (string?)input.Attribute("name") is "thin_film_thickness");

        Assert.Equal(("0.4", null), ((string?)input.Attribute("value"), (string?)input.Attribute("unit")));
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task AColorPictureOfTwoLanesGivesItsOwnAndTheThirdComesFromElsewhere(bool tiled) {
        MaterialMaps maps = Pair([MaterialProperty.Base], static x => material_texel.Unformed.With(MaterialProperty.Base, [0.2f + 0.1f * x, 0.4f + 0.2f * x, 0.6f - 0.3f * x, 1f]));
        MaterialMaps placed = tiled ? maps with { Placement = new MapPlacement.Tile(UnitsNet.Length.FromMeters(1d)) } : maps;
        MaterialX format = new() {
            Textures = new TextureSet("pair", [
                Laid("pair", new TextureLane(MaterialProperty.Base), new TextureLane(MaterialProperty.Base, 1)) with { Color = true }, Laid("blue", new TextureLane(MaterialProperty.Base, 2)),
            ]),
        };

        XElement graph = Assert.IsType<XElement>(format.Document(placed, "pair").ThrowIfFail().Graph.Root);
        MaterialMaps read = (await ReturnedAsync(format, placed, "pair.mtlx")).Maps;

        Assert.Equal(["color3", "float"], graph.Elements(tiled ? "tiledimage" : "image").Select(static image => (string?)image.Attribute("type")), StringComparer.Ordinal);
        Assert.Equal(["0", "1"], graph.Elements("extract").Elements("input").Where(static input => (string?)input.Attribute("name") is "index")
            .Select(static input => (string?)input.Attribute("value")), StringComparer.Ordinal);
        _ = Assert.Single(graph.Elements("combine3"));
        Assert.All([0, 1], x => Expect.Close(new(0.2f + 0.1f * x, 0.4f + 0.2f * x, 0.6f - 0.3f * x, 1f), Sampled(read, x).Values(MaterialProperty.Base), 1e-3f));
    }

    [Theory]
    [InlineData(0f)]
    [InlineData(0.5f)]
    public async Task AnEvenShadeAndHeightReturnWithoutAPicture(float visibility) {
        MaterialMaps maps = MaterialMaps.Of(MaterialValues.Empty.With(MaterialProperty.Height, [-0.02f]).With(MaterialProperty.Visibility, [visibility])).ThrowIfFail();
        XElement graph = Assert.IsType<XElement>(new MaterialX().Document(maps, "sunk").ThrowIfFail().Graph.Root);
        string? named = (string?)Assert.Single(graph.Elements("output"), static output => (string?)output.Attribute("name") is "occlusion").Attribute("nodename");

        _ = Assert.Single(graph.Elements("constant"), node => string.Equals((string?)node.Attribute("name"), named, StringComparison.Ordinal));
        foreach ((MaterialFormat format, string file) in new (MaterialFormat, string)[] {
            (new MaterialX(), "sunk.mtlx"), (new UsdMaterials(), "sunk.usda"), (new UsdMaterials { OpenPbr = false }, "plain.usda"),
        }) {
            string path = await fixtures.PathAsync(file);
            Seq<string> written = await format.Write(maps, path).RunAsync(TestContext.Current.CancellationToken);
            material_texel texel = Sampled((await OpenedAsync(format, path)).Maps, 0);

            _ = Assert.Single(written);
            Expect.Close([-0.02f, visibility], [texel.height, texel.visibility], 1e-6f);
        }
    }

    [Fact]
    public void AnUprightLitFaceStatesNeitherShadeNorHeight() {
        XElement graph = Assert.IsType<XElement>(new MaterialX().Document(MaterialMaps.Of(MaterialValues.Empty).ThrowIfFail(), "plain").ThrowIfFail().Graph.Root);

        Assert.Empty(graph.Elements("output"));
        Assert.Empty(graph.Elements("displacement"));
    }

    [Fact]
    public async Task AShadeThatVariesTakesOnePictureInEveryFormat() {
        MaterialMaps maps = Pair([MaterialProperty.Visibility], static x => material_texel.Unformed.With(MaterialProperty.Visibility, [x]));
        foreach ((MaterialFormat format, string file) in new (MaterialFormat, string)[] { (new MaterialX(), "worn.mtlx"), (new UsdMaterials(), "worn.usda") }) {
            string path = await fixtures.PathAsync(file);
            Seq<string> written = await format.Write(maps, path).RunAsync(TestContext.Current.CancellationToken);
            MaterialMaps read = (await OpenedAsync(format, path)).Maps;

            Assert.Equal(2, written.Count);
            Expect.Close([0f, 1f], [Sampled(read, 0).visibility, Sampled(read, 1).visibility], 1e-6f);
        }
    }

    [Theory]
    [InlineData("", 1, 0.5f)]
    [InlineData("""<input name="occlusion" type="float" value="0.25" />""", 1, 0.25f)]
    [InlineData("", 2, 1f)]
    public async Task AShadeBesideOneMaterialIsItsOwnUnlessItStatesAnother(string stated, int materials, float expected) {
        XDocument document = XDocument.Parse($"""
            <materialx version="1.39">
              <constant name="half" type="float"><input name="value" type="float" value="0.5" /></constant>
              <constant name="other" type="float"><input name="value" type="float" value="0.75" /></constant>
              <open_pbr_surface name="surface" type="surfaceshader" />
              <output name="wear" type="float" nodename="other" />
              <output name="occlusion" type="float" nodename="half" />
              {string.Concat(Enumerable.Range(0, materials).Select(at => string.Create(CultureInfo.InvariantCulture,
                  $"""<surfacematerial name="M{at}" type="material"><input name="surfaceshader" type="surfaceshader" nodename="surface" />{stated}</surfacematerial>""")))}
            </materialx>
            """);

        Seq<MaterialImport> read = await MaterialX.Read(document, static file => IO.fail<PixelFrame>(Errors.ParseError(file))).RunAsync(TestContext.Current.CancellationToken);

        Assert.Equal(Enumerable.Repeat(expected, materials), read.Map(static import => Sampled(import.Maps, 0).visibility));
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
        Expect.Close(new(0.5f, 0.25f, 0.125f, 1f), texel.Values(MaterialProperty.Color), 1e-5f);
        Expect.Close([1f, 0.3f], [texel.surface.conductor[3], texel.surface.roughness], 1e-5f);
    }
}
