using System.Numerics;
using System.Runtime.InteropServices;
using System.Runtime.Intrinsics;
using System.Text.Json.Nodes;
using Rasm.Geometry.Meshes;
using Rasm.Imaging;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Materials.Interchange;
using Rasm.Materials.Maps;
using Rasm.Testing;
using Xunit;
using static Rasm.Imaging.Shading.ShadingTypes;

namespace Rasm.Materials.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class GltfMaterialsTests(Fixtures fixtures) {
    private static readonly PixelExtent s_size = PixelExtent.Validated(32, 16).ThrowIfFail();

    private static material_texel Sampled(MaterialMaps maps, int at) => maps.Sample(new(at % maps.Extent.Width, at * 3 % maps.Extent.Height)).IfNone(static () => throw new InvalidOperationException(nameof(MaterialMaps.Sample)));

    private static MaterialMaps Mapped(MaterialValues constants, Seq<material_property> varying, Func<float, material_texel, material_texel> texel)
        => MaterialMaps.Of(s_size, new(0, 0, s_size.Width, s_size.Height), varying, index => texel(index % s_size.Width / 31f, constants.Texel))
            .Bind(maps => MaterialMaps.Of(constants, toSeq(maps.Planes))).ThrowIfFail();

    private static Seq<float> Listed(JsonNode? numbers) => toSeq(numbers!.AsArray()).Map(static number => (float)number!).Strict();

    private async Task<(JsonNode Root, string Path)> WrittenAsync(MaterialMaps maps, Option<MaterialShape> shape = default) {
        string path = await fixtures.PathAsync("written.gltf");
        _ = await new GltfMaterials { Shape = shape }.Write(maps, path).RunAsync(TestContext.Current.CancellationToken);
        return (JsonNode.Parse(await File.ReadAllTextAsync(path, TestContext.Current.CancellationToken))!, path);
    }

    private async Task<material_texel> ReadAsync(string material, string extension = "KHR_materials_unlit") {
        string path = await fixtures.PathAsync("foreign.gltf");
        await File.WriteAllTextAsync(path, $$"""{ "asset": { "version": "2.0" }, "extensionsUsed": ["{{extension}}"], "materials": [{{material}}] }""", TestContext.Current.CancellationToken);
        return Assert.Single(await new GltfMaterials().Read(path).RunAsync(TestContext.Current.CancellationToken)).Maps.Values.Texel;
    }

    // --- [CONVERSIONS]

    [Fact]
    public void AConversionToAFormatAndItsInverseReturnTheValue() {
        float[] shares = [0f, 0.1f, 0.35f, 0.6f, 0.85f];
        Assert.All(shares.SelectMany(static _ => new[] { 1.05f, 1.3f, 1.5f, 1.8f, 2.6f }, static (share, index) => (share, index)), static row => {
            float trapped = surface_coat_trap(row.index);
            float narrow = surface_roughness_narrow(row.share, 0.6f);
            Expect.Close([row.index, row.share, row.share, row.share, row.share, row.share], [
                surface_reflectance_index(surface_index_reflect(row.index)),
                surface_coat_unveil(row.share * surface_coat_veil(row.share, 0.7f, 0.9f, 0.8f, trapped), 0.7f, 0.9f, 0.8f, trapped),
                surface_sheen_fuzz(surface_fuzz_sheen(row.share)),
                surface_elongation_roughness(narrow, surface_roughness_elongate(row.share, 0.6f)),
                surface_roughness_gather(surface_roughness_spread(row.share, 0f, 0.5f, 0.4f), 0.5f, 0.4f),
                surface_roughness_gather(surface_roughness_spread(row.share, 0f, 0.95f, 0.4f), 0.95f, 0.4f),
            ], 2e-3f);
        });
        Expect.Close([0.04f, 1f - (0.96f / 2.25f)], [surface_index_reflect(1.5f), surface_coat_trap(1.5f)], 1e-6f);
    }

    [Fact]
    public void ACoatWidensTheHighlightBeneathAsTheGraphOfOpenPbrMixesIt()
        => Expect.Close([0.1f, 0.34736f, 0.59472f], [surface_roughness_spread(0.1f, 0f, 0f, 0.5f), surface_roughness_spread(0.1f, 0f, 0.5f, 0.5f), surface_roughness_spread(0.1f, 0f, 1f, 0.5f)], 1e-5f);

    // --- [WRITING]

    [Fact]
    public async Task ConstantsAreWrittenInTheUnitsEachExtensionDefines() {
        JsonNode material = (await WrittenAsync(MaterialMaps.Of(MaterialValues.Empty.With(material_property.transmission, [0.5f, 0.75f, 1f, 1f]).With(material_property.transmission_depth, [0.02f])
            .With(material_property.dispersion, [1f / 40f]).With(material_property.thin_film_weight, [1f]).With(material_property.thin_film_thickness, [0.25f])
            .With(material_property.thin_film_ior, [1.75f]).With(material_property.emission, [1f, 0.5f, 0.25f, 800f])).ThrowIfFail())).Root["materials"]![0]!;

        Assert.Equal((0.5f, 0.02f, 0.02f, 250f, 1.75f, 800f), (
            Number("KHR_materials_dispersion", "dispersion"), Number("KHR_materials_volume", "attenuationDistance"), Number("KHR_materials_volume", "thicknessFactor"),
            Number("KHR_materials_iridescence", "iridescenceThicknessMaximum"), Number("KHR_materials_iridescence", "iridescenceIor"), Number("KHR_materials_emissive_strength", "emissiveStrength")));
        Assert.Equal(Seq(1f, 0.5f, 0.25f), Listed(material["emissiveFactor"]));

        float Number(string extension, string field) => (float)material["extensions"]![extension]![field]!;
    }

    [Theory]
    [InlineData(".glb")]
    [InlineData(".gltf")]
    public async Task ATileReturnsAtItsSizeWithEveryPropertyToldAsKept(string extension) {
        MaterialValues constants = MaterialValues.Empty.With(material_property.coat, [0.5f, 0.75f, 1f, 1f]).With(material_property.coat_ior, [1.4f]).With(material_property.coat_darkening, [1f])
            .With(material_property.base_diffuse_roughness, [0.5f]).With(material_property.pores, [0.25f]);
        MaterialMaps maps = Mapped(constants, [
            material_property.@base, material_property.specular_roughness, material_property.slope, material_property.coat_slope, material_property.coat, material_property.visibility,
        ], static (at, texel) => texel.With(material_property.@base, [at, 0.5f, 0.25f, 1f]).With(material_property.specular_roughness, [0.3f + (0.6f * at)]).With(material_property.slope, [at - 0.5f, 0.25f])
            .With(material_property.coat_slope, [0f, at / 4f]).With(material_property.coat, [0.5f, 0.75f, 1f, at]).With(material_property.visibility, [1f - (at / 2f)])) with {
            Placement = new MapPlacement.Tile(UnitsNet.Length.FromMeters(0.5d)),
        };
        string path = await fixtures.PathAsync($"tile{extension}");
        _ = await new GltfMaterials().Write(maps, path).RunAsync(TestContext.Current.CancellationToken);
        MaterialImport import = Assert.Single(await new GltfMaterials().Read(path).RunAsync(TestContext.Current.CancellationToken));
        Seq<material_property> kept = new GltfMaterials().Fidelity(maps).ThrowIfFail().Filter(static row => row.Rule.Fidelity is Fidelity.Kept).Map(static row => row.Property);

        Assert.Equal((maps.Placement, Seq<string>()), (import.Maps.Placement, import.Unread));
        Assert.True(kept.Count >= 5);
        Assert.All(Enumerable.Range(0, 32), at => Assert.All(kept + Seq(material_property.coat, material_property.coat_ior, material_property.pores), property =>
            Expect.Close(Sampled(maps, at).Values(property), Sampled(import.Maps, at).Values(property), 2.5e-2f, $"{property} at {at}")));
    }

    [Fact]
    public async Task AMeshStandsAtItsPlaceInMetersWithTheTangentsItsDirectionNeeds() {
        MeshBody body = new(new Vector3[] { Vector3.Zero, new(1000f, 0f, 0f), new(0f, 1000f, 0f) }, new uint[] { 0, 1, 2 }) {
            Frame = new(0.001f, 0f, 0f, 0f, 0f, 0f, -0.001f, 0f, 0f, 0.001f, 0f, 0f, 0f, 0f, 0f, 1f), Origin = (4d, 5d, 6d),
            Normals = new(new[] { Vector3.UnitZ }, new uint[] { 0, 0, 0 }), Coordinates = new(new[] { Vector2.Zero, Vector2.UnitX, Vector2.UnitY }),
        };
        MaterialMaps brushed = MaterialMaps.Of(MaterialValues.Empty.With(material_property.anisotropy, [0.5f, 0f])).ThrowIfFail();
        (JsonNode root, string path) = await WrittenAsync(brushed, Some<MaterialShape>(new MaterialShape.Mesh(body)));

        byte[] data = await File.ReadAllBytesAsync(Path.ChangeExtension(path, ".bin"), TestContext.Current.CancellationToken);
        Assert.Equal(Seq(4f, 5f, 6f), Listed(root["nodes"]![0]!["translation"]));
        Assert.Equal(Seq(0f, 0f, 0f, 1f, 0f, 0f, 0f, 0f, -1f), Lanes("POSITION"));
        Assert.Equal(Seq(1f, 0f, 0f, 1f, 1f, 0f, 0f, 1f, 1f, 0f, 0f, 1f), Lanes("TANGENT"));
        Assert.Equal(Seq(0f, 1f, 1f, 1f, 0f, 0f), Lanes("TEXCOORD_0"));

        Seq<float> Lanes(string semantic) {
            JsonNode accessor = root["accessors"]![(int)root["meshes"]![0]!["primitives"]![0]!["attributes"]![semantic]!]!;
            JsonNode view = root["bufferViews"]![(int)accessor["bufferView"]!]!;
            return toSeq(MemoryMarshal.Cast<byte, float>(data.AsSpan((int?)view["byteOffset"] ?? 0, (int)view["byteLength"]!)).ToArray());
        }
    }

    // --- [READING]

    [Fact]
    public async Task AMaterialThatStatesNothingIsRoughMetalAsTheFormatDefaultsIt() {
        metal_surface_properties surface = (await ReadAsync("{}")).surface;
        Assert.Equal((1f, 1f), (surface.conductor[3], surface.roughness));
        Assert.Equal(0f, (await ReadAsync("""{ "extensions": { "KHR_materials_unlit": {} } }""")).surface.conductor[3]);
    }

    [Theory]
    [InlineData("0.5, 0.25, 0.125", "0.04, 0.04, 0.04", 0f, 0.48f, 0.24f, 0.12f)]
    [InlineData("0, 0, 0", "0.95, 0.64, 0.54", 1f, 0.95f, 0.64f, 0.54f)]
    public async Task ColorsDividedIntoDiffuseAndSpecularReadAsBodyOrMetal(string diffuse, string specular, float metalness, params float[] color) {
        metal_surface_properties surface = (await ReadAsync($$"""
            { "extensions": { "KHR_materials_pbrSpecularGlossiness": { "diffuseFactor": [{{diffuse}}, 1], "specularFactor": [{{specular}}], "glossinessFactor": 0.75 } } }
            """, "KHR_materials_pbrSpecularGlossiness")).surface;

        Expect.Close([metalness, 0.25f, .. color], [surface.conductor[3], surface.roughness, surface.@base[0], surface.@base[1], surface.@base[2]], 1e-3f);
    }

    [Fact]
    public async Task ADirectionTurnsAgainstTheClockFromTheTangent() {
        Vector64<float> moment = (await ReadAsync("""
            { "pbrMetallicRoughness": { "roughnessFactor": 0.5 }, "extensions": { "KHR_materials_anisotropy": { "anisotropyStrength": 0.75, "anisotropyRotation": 0.7853982 } } }
            """, "KHR_materials_anisotropy")).surface.anisotropy;

        Expect.Close([0f], [moment[0]], 1e-5f);
        Assert.True(moment[1] < -0.1f);
    }

    [Fact]
    public async Task AFlashFromInsideABodyTintsItsColorAndLeavesTheHighlightAlone() {
        MaterialMaps wood = MaterialMaps.Of(MaterialValues.Empty.With(material_property.@base, [0.5f, 0.5f, 0.5f, 1f]).With(material_property.specular_roughness, [0.25f])
            .With(material_property.haze, [1f, 0.5f, 0.25f, 0.8f]).With(material_property.haze_roughness, [0.75f]).With(material_property.haze_within, [1f])).ThrowIfFail();
        JsonNode material = (await WrittenAsync(wood)).Root["materials"]![0]!["pbrMetallicRoughness"]!;

        Expect.Close([0.5f, 0.3f, 0.2f, 1f, 0.25f], [.. Listed(material["baseColorFactor"]), (float)material["roughnessFactor"]!], 1e-5f);
    }

    // --- [FIDELITY]

    [Fact]
    public void AHostStatesItsOwnRulesAndTheFirstThatHoldsDecides() {
        FidelityTable host = new("Host", new FidelityRule(Fidelity.Dropped), HashMap((material_property.coat, Seq(
            new FidelityRule(Fidelity.Approximated) { When = FidelityCondition.Tinted }, new FidelityRule(Fidelity.Kept)))));

        Assert.Equal((Fidelity.Kept, Fidelity.Approximated), (Told([1f, 1f, 1f, 1f]), Told([0.5f, 0.5f, 0.5f, 1f])));

        Fidelity Told(float[] coat) => Assert.Single(host.Of(MaterialMaps.Of(MaterialValues.Empty.With(material_property.coat, coat)).ThrowIfFail()).ThrowIfFail(),
            static row => row.Property is material_property.coat).Rule.Fidelity;
    }

    [Fact]
    public void WhatItsWeightSwitchesOffIsNotTold() {
        MaterialValues off = MaterialValues.Empty.With(material_property.thin_film_thickness, [0.5f]).With(material_property.glint_roughness, [0.25f]).With(material_property.coat_ior, [1.8f]);

        Assert.DoesNotContain(new GltfMaterials().Fidelity(MaterialMaps.Of(off).ThrowIfFail()).ThrowIfFail(), static row =>
            row.Property is material_property.thin_film_thickness or material_property.glint_roughness or material_property.coat_ior);
        Assert.Contains(new GltfMaterials().Fidelity(MaterialMaps.Of(off.With(material_property.glint_density, [1e6f])).ThrowIfFail()).ThrowIfFail(), static row =>
            row is { Property: material_property.glint_roughness, Rule.Fidelity: Fidelity.Dropped, IsSeen: true });
    }
}
