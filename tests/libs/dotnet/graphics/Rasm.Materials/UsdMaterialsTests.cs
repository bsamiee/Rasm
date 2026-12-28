using System.IO.Compression;
using System.Numerics;
using System.Text;
using System.Text.RegularExpressions;
using Rasm.Geometry.Meshes;
using Rasm.Imaging;
using Rasm.Imaging.Pixels;
using Rasm.Materials.Interchange;
using Rasm.Materials.Maps;
using Rasm.Testing;
using Xunit;

namespace Rasm.Materials.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed partial class UsdMaterialsTests(Fixtures fixtures) {
    private const string Paint = """
        #usda 1.0
        (
            metersPerUnit = 0.01
            upAxis = "Y"
        )

        def Material "Paint"
        {
            token outputs:surface.connect = </Paint/Net.outputs:surface>

            def NodeGraph "Net"
            {
                float inputs:gloss = 0.25
                token outputs:surface.connect = </Paint/Net/Surface.outputs:surface>

                def Shader "Surface"
                {
                    uniform token info:id = "UsdPreviewSurface"
                    color3f inputs:diffuseColor = (0.5, 0.25, 0.125)
                    float inputs:roughness.connect = </Paint/Net.inputs:gloss>
                    float inputs:clearcoat = 1
                    float inputs:clearcoatRoughness = 0.125
                    token inputs:opacityMode = "presence"
                    float inputs:opacity = 0.75
                    float inputs:displacement = 2
                    color3f inputs:emissiveColor = (4, 2, 1)
                    token outputs:surface
                }
            }
        }
        """;

    private const string PaintByUsdCore2611 = """
        UFhSLVVTREMACAAAAAAAAHsEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAHsUrkfheoQ/AQAAAAAAAAAEAAAAAQAAAAAAAAAKAAAAAQAAAAAAAAALAAAAAQAA
        AAAAAAAOAAAAAgAAAAAAAAAPAAAACwAAAAoAAAAAAAAAEQAAABIAAAATAAAAFAAAABUAAAAWAAAAFwAAABgAAAAZAAAACwAAAAAAAD8AAIA+AAAAPgMBAAAAAAAAAAoAAAADAQAAAAAAAAAOAAAAAwEAAAAAAAAAEAAAACMAAAAAAAAAjQEA
        AAAAAABJAQAAAAAAAADxbzstKQBtZXRlcnNQZXJVbml0AFkAdXBBeGlzAFBhaW50AHByaW1DaGlsZHJlbgAAc3BlY2lmaWVyAE1hdGVyaWFsAHR5cGVOYW1lAE5ldABvdXRwdXRzOnN1cmZhY2UAcHJvcGVydGllcwBOb2RlR3JhcGgAU3Vy
        ZmFjZQBpbiwA9AVnbG9zcwBTaGFkZXIAaW5mbzppZBwAsGRpZmZ1c2VDb2xvHAABMACUcm91Z2huZXNzJQCdY2xlYXJjb2F0EQAcUisApW9wYWNpdHlNb2R/AAMTAAQ8ALVkaXNwbGFjZW1lblAAc2VtaXNzaXaHAPQUY3VzdG9tAHRva2Vu
        AHZhcmlhYmlsaXR5AFVzZFByZXZpZXfiAKBkZWZhdWx0AGZsngAQY8YA8A0zZgBwcmVzZW5jZQBjb25uZWN0aW9uUGF0aHMAAAAAAAAAAAAeAAAAAAAAACUAAAAAAAAAAPATAAAAAFVVVVUVBUAAAQICAgL8B/38B/0DDu8TAusTAusVBLUA
        AAAAAAAAACBYAAEAMAkAAgcAQQALQGAIABEpBgBQAAAqQAgHAEEAC0BsCAAzKQB4CAARDQgAMQtAhAgAMykAkAgAERAIADELQKAIAARIADEBQBsQADELQAEIADEsQB0IADMLQB8IAAEHAPAAACxAAACAPwAACEAAAAA+CAARIBkAMQtA0AgA
        EBgGABBAGAAgBAJKABAYMAABKAAxAABAOAAQISIAQQALQNwIADMiAOkIAID2AAAAAAAiAFIAAAAAAAAAWAAAAAAAAAAA8EYBAAAAQQEVVBRQQUVVVVRVRRUVVVFRRRUFAP0E+QQE9gQH9A3wDQTtDQQC7A0I/QTqDQQF6Q0I/QboDQQH5w0E
        COYNBAnlDQQK5A0EC+MNBAziDQTuEQAAAAAAAAARAAAAAAAAABQAAAAAAAAAAPACAQAAAFEVAAQBAA7zCAT1AgMbAAAAAAAAAADwCQMAAABVVUUVAQb+8RXnBBnh/f/6/wIBCBMAAAAAAAAAAPABAAAAAFFRAAAB/wH/Af8B/hEAAAAAAAAA
        DwAAAAAAAAAA0AEAAAABAABQAQAC/wIOAAAAAAAAAADABQAAAAUBAAAAAAQEDgAAAAAAAAAAwAAAAAAFAQAAAAf/+wYAAAAAAAAAVE9LRU5TAAAAAAAAAAAAAAMBAAAAAAAAYQEAAAAAAABTVFJJTkdTAAAAAAAAAAAAZAIAAAAAAAAIAAAA
        AAAAAEZJRUxEUwAAAAAAAAAAAABsAgAAAAAAAPIAAAAAAAAARklFTERTRVRTAAAAAAAAAF4DAAAAAAAAaAAAAAAAAABQQVRIUwAAAAAAAAAAAAAAxgMAAAAAAABqAAAAAAAAAFNQRUNTAAAAAAAAAAAAAAAwBAAAAAAAAEsAAAAAAAAA
        """;

    private static readonly PixelExtent s_size = PixelExtent.Validated(32, 16).ThrowIfFail();

    private static material_texel Sampled(MaterialMaps maps, int at) => maps.Sample(new(at % maps.Extent.Width, at * 3 % maps.Extent.Height)).IfNone(static () => throw new InvalidOperationException(nameof(MaterialMaps.Sample)));

    private static MaterialMaps Tile() => MaterialMaps.Of(s_size, new(0, 0, s_size.Width, s_size.Height), [
        material_property.@base, material_property.specular_roughness, material_property.slope, material_property.coat_height, material_property.height, material_property.visibility, material_property.transmission_depth,
    ], static index => (index % s_size.Width / 31f) switch {
        var at => material_texel.Unformed.With(material_property.@base, [at, 0.5f, 0.25f, 1f]).With(material_property.specular_roughness, [0.3f + (0.6f * at)]).With(material_property.slope, [at - 0.5f, 0.25f])
            .With(material_property.height, [0.002f * at]).With(material_property.coat_height, [0.002f * at]).With(material_property.visibility, [1f - (at / 2f)]).With(material_property.transmission_depth, [0.01f + (0.01f * at)]),
    }).Bind(static maps => MaterialMaps.Of(MaterialValues.Empty.With(material_property.transmission, [0.5f, 0.75f, 1f, 0.5f]).With(material_property.pores, [0.25f]), toSeq(maps.Planes))).ThrowIfFail() with {
        Placement = new MapPlacement.Tile(UnitsNet.Length.FromMeters(0.5d)),
    };

    private async Task<string> SavedAsync(string name, ReadOnlyMemory<byte> data) {
        string path = await fixtures.PathAsync(name);
        await File.WriteAllBytesAsync(path, data, TestContext.Current.CancellationToken);
        return path;
    }

    private static async Task<MaterialImport> OpenedAsync(string path) => Assert.Single(await new UsdMaterials().Read(path).RunAsync(TestContext.Current.CancellationToken));

    // --- [READING]

    [Fact]
    public async Task ALayerReadsAlikeFromTextAndFromTheBinaryPixarWrites() {
        foreach (string path in new[] { await SavedAsync("paint.usda", Encoding.UTF8.GetBytes(Paint)), await SavedAsync("paint.usdc", Convert.FromBase64String(PaintByUsdCore2611)) }) {
            MaterialImport import = await OpenedAsync(path);
            material_texel texel = import.Maps.Values.Texel;

            Assert.Equal(("Paint", Seq<string>()), (import.Name, import.Unread));
            Expect.Close([0.5f, 0.25f, 0.125f, 0.75f, 0.02f], [texel.surface.@base[0], texel.surface.@base[1], texel.surface.@base[2], texel.surface.opacity, texel.height], 1e-5f);
            Expect.Close([1f, 0.125f, 4f, 0.5f], [texel.surface.coat[3], texel.surface.coat_roughness, texel.surface.emission[3], texel.surface.emission[1]], 1e-5f);
            Expect.Close([0.25f], [float.RootN(float.Pow(texel.surface.roughness, 4f) + (2f * float.Pow(0.125f, 4f)), 4)], 1e-5f);
        }
    }

    [Fact]
    public async Task EverythingALayerLeavesToOtherFilesIsNamedInTheRefusal() {
        string path = await SavedAsync("composed.usda", """
            #usda 1.0
            ( subLayers = [@look.usda@ (offset = 10; scale = 2)] )
            def Material "Wall" (
                references = @wall.usda@</Wall> (offset = 1)
                prepend variantSets = "finish"
            )
            {
                float inputs:age.timeSamples = { 0: 1, 1: 2 }
                variantSet "finish" = { "matte" { float inputs:gloss = 0 } }
            }
            """u8.ToArray());

        string message = (await Expect.FailReasonAsync(new UsdMaterials().Read(path), ImagingReason.Unsupported)).Message;
        Assert.All(new[] { "/ subLayers", "/Wall references", "/Wall variantSets", "/Wall inputs:age.timeSamples" }, arc => Assert.Contains(arc, message, StringComparison.Ordinal));
    }

    // --- [WRITING]

    [Theory]
    [InlineData(".usda", true)]
    [InlineData(".usdz", true)]
    [InlineData(".usdz", false)]
    public async Task ATileReturnsAtItsSizeWithEveryPropertyOneOfItsSurfacesKeeps(string extension, bool openPbr) {
        (UsdMaterials format, MaterialMaps tile) = (new() { OpenPbr = openPbr }, Tile());
        string path = await fixtures.PathAsync($"tile{extension}");
        _ = await format.Write(tile, path).RunAsync(TestContext.Current.CancellationToken);
        MaterialImport import = await OpenedAsync(path);
        Seq<material_property> kept = format.Fidelity(tile).ThrowIfFail().Filter(static row => row.Rule.Fidelity is Fidelity.Kept).Map(static row => row.Property).Distinct().Strict();

        Assert.Equal((tile.Placement, Seq<string>()), (import.Maps.Placement, import.Unread));
        Assert.True(kept.Count >= 5);
        Assert.All(Enumerable.Range(0, 32), at => Assert.All(kept.Add(material_property.pores), property =>
            Expect.Close(Sampled(tile, at).Values(property), Sampled(import.Maps, at).Values(property), 1e-2f, $"{property} at {at}")));
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task LightReadsInTheLuminanceItsFileStatesForOne(bool openPbr) {
        MaterialMaps lamp = MaterialMaps.Of(MaterialValues.Empty.With(material_property.emission, [1f, 0.5f, 0.25f, 4f])).ThrowIfFail();
        string path = await fixtures.PathAsync("lamp.usda");
        _ = await new UsdMaterials { OpenPbr = openPbr }.Write(lamp, path).RunAsync(TestContext.Current.CancellationToken);
        string layer = await File.ReadAllTextAsync(path, TestContext.Current.CancellationToken);
        MaterialImport stated = await OpenedAsync(path);
        MaterialImport scene = await OpenedAsync(await SavedAsync("scene.usda", Encoding.UTF8.GetBytes(layer.Replace("double candela_per_square_meter = 1\n", "double candela_per_square_meter = 203\n", StringComparison.Ordinal))));

        Expect.Close([4f, 812f, 0.5f], [stated.Maps.Values.Texel.surface.emission[3], scene.Maps.Values.Texel.surface.emission[3], scene.Maps.Values.Texel.surface.emission[1]], 1e-3f);
    }

    [Fact]
    public async Task APackageHoldsItsFilesUncompressedAtMultiplesOf64Bytes() {
        string path = await fixtures.PathAsync("tile.usdz");
        _ = await new UsdMaterials().Write(Tile(), path).RunAsync(TestContext.Current.CancellationToken);
        byte[] data = await File.ReadAllBytesAsync(path, TestContext.Current.CancellationToken);
        await using ZipArchive archive = new(new MemoryStream(data), ZipArchiveMode.Read);

        Assert.Equal("tile.usda", archive.Entries[0].FullName);
        _ = archive.Entries.Aggregate(0, (at, entry) => {
            int start = at + 30 + BitConverter.ToUInt16(data, at + 26) + BitConverter.ToUInt16(data, at + 28);
            Assert.Equal((0, entry.Length), (start % 64, entry.CompressedLength));
            return start + (int)entry.Length;
        });
    }

    [Fact]
    public async Task AMeshStandsAtItsPlaceInMetersAndOpenPbrLengthsInCentimeters() {
        MeshBody body = new(new Vector3[] { Vector3.Zero, new(1000f, 0f, 0f), new(0f, 1000f, 0f) }, new uint[] { 0, 1, 2 }) {
            Frame = new(0.001f, 0f, 0f, 0f, 0f, 0f, -0.001f, 0f, 0f, 0.001f, 0f, 0f, 0f, 0f, 0f, 1f), Origin = (512345.678d, 0d, 4123456.789d),
            Normals = new(new[] { Vector3.UnitZ }, new uint[] { 0, 0, 0 }), Coordinates = new(new[] { Vector2.Zero, Vector2.UnitX, Vector2.UnitY }),
        };
        MaterialMaps glass = MaterialMaps.Of(MaterialValues.Empty.With(material_property.transmission, [0.5f, 0.75f, 1f, 1f]).With(material_property.transmission_depth, [0.02f])).ThrowIfFail();
        string path = await fixtures.PathAsync("pane.usda");
        _ = await new UsdMaterials { Shape = Some<MaterialShape>(new MaterialShape.Mesh(body)) }.Write(glass, path).RunAsync(TestContext.Current.CancellationToken);
        string layer = Spaces.Replace(await File.ReadAllTextAsync(path, TestContext.Current.CancellationToken), " ");

        Assert.All(new[] {
            "point3f[] points = [(0, 0, 0), (1, 0, 0), (0, 0, -1)]", "double3 xformOp:translate = (512345.678, 0, 4123456.789)", "metersPerUnit = 1",
            "float inputs:transmission_depth = 2 ( customData = { string unit = \"centimeter\" } )",
        }, stated => Assert.Contains(stated, layer, StringComparison.Ordinal));
        MaterialImport import = await OpenedAsync(path);
        Expect.Close([0.02f], [import.Maps.Values.Texel.surface.transmission_depth], 1e-6f);
    }

    [GeneratedRegex(@"\s+")]
    private static partial Regex Spaces { get; }
}
