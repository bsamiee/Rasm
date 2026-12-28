using System.Numerics;
using System.Runtime.InteropServices;
using System.Runtime.Intrinsics;
using System.Text.Json.Nodes;
using Rasm.Geometry.Meshes;
using Rasm.Imaging.Shading;
using Rasm.Materials.Interchange;
using Rasm.Materials.Maps;
using Rasm.Testing;
using Xunit;

namespace Rasm.Materials.Tests.Interchange;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class GltfMaterialsTests(Fixtures fixtures) {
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

    // --- [WRITING]

    [Fact]
    public async Task ConstantsAreWrittenInTheUnitsEachExtensionDefines() {
        JsonNode material = (await WrittenAsync(MaterialMaps.Of(MaterialValues.Empty.With(MaterialProperty.Transmission, [0.5f, 0.75f, 1f, 1f]).With(MaterialProperty.TransmissionDepth, [0.02f])
            .With(MaterialProperty.Dispersion, [1f / 40f]).With(MaterialProperty.ThinFilmWeight, [1f]).With(MaterialProperty.ThinFilmThickness, [0.25f])
            .With(MaterialProperty.ThinFilmIor, [1.75f]).With(MaterialProperty.Emission, [1f, 0.5f, 0.25f, 800f])).ThrowIfFail())).Root["materials"]![0]!;

        Assert.Equal((0.5f, 0.02f, 0.02f, 250f, 1.75f, 800f), (
            Number("KHR_materials_dispersion", "dispersion"), Number("KHR_materials_volume", "attenuationDistance"), Number("KHR_materials_volume", "thicknessFactor"),
            Number("KHR_materials_iridescence", "iridescenceThicknessMaximum"), Number("KHR_materials_iridescence", "iridescenceIor"), Number("KHR_materials_emissive_strength", "emissiveStrength")));
        Assert.Equal(Seq(1f, 0.5f, 0.25f), Listed(material["emissiveFactor"]));

        float Number(string extension, string field) => (float)material["extensions"]![extension]![field]!;
    }

    [Fact]
    public async Task AMeshStandsAtItsPlaceInMetersWithTheTangentsItsDirectionNeeds() {
        MeshBody body = new(new Vector3[] { Vector3.Zero, new(1000f, 0f, 0f), new(0f, 1000f, 0f) }, new uint[] { 0, 1, 2 }) {
            Frame = new(0.001f, 0f, 0f, 0f, 0f, 0f, -0.001f, 0f, 0f, 0.001f, 0f, 0f, 0f, 0f, 0f, 1f), Origin = (4d, 5d, 6d),
            Normals = new(new[] { Vector3.UnitZ }, new uint[] { 0, 0, 0 }), Coordinates = new(new[] { Vector2.Zero, Vector2.UnitX, Vector2.UnitY }),
        };
        MaterialMaps brushed = MaterialMaps.Of(MaterialValues.Empty.With(MaterialProperty.Anisotropy, [0.5f, 0f])).ThrowIfFail();
        (JsonNode root, string path) = await WrittenAsync(brushed, Some(MaterialShape.Mesh(body)));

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
        shading_surface_properties surface = (await ReadAsync("{}")).surface;
        Assert.Equal((1f, 1f), (surface.conductor[3], surface.roughness));
        Assert.Equal(0f, (await ReadAsync(/*lang=json,strict*/ """{ "extensions": { "KHR_materials_unlit": {} } }""")).surface.conductor[3]);
    }

    [Theory]
    [InlineData("0.5, 0.25, 0.125", "0.04, 0.04, 0.04", 0f, 0.48f, 0.24f, 0.12f)]
    [InlineData("0, 0, 0", "0.95, 0.64, 0.54", 1f, 0.95f, 0.64f, 0.54f)]
    public async Task ColorsDividedIntoDiffuseAndSpecularReadAsBodyOrMetal(string diffuse, string specular, float metalness, params float[] color) {
        shading_surface_properties surface = (await ReadAsync($$"""
            { "extensions": { "KHR_materials_pbrSpecularGlossiness": { "diffuseFactor": [{{diffuse}}, 1], "specularFactor": [{{specular}}], "glossinessFactor": 0.75 } } }
            """, "KHR_materials_pbrSpecularGlossiness")).surface;

        Expect.Close([metalness, 0.25f, .. color], [surface.conductor[3], surface.roughness, surface.@base[0], surface.@base[1], surface.@base[2]], 1e-3f);
    }

    [Fact]
    public async Task ADirectionTurnsAgainstTheClockFromTheTangent() {
        Vector64<float> moment = (await ReadAsync(/*lang=json,strict*/ """
            { "pbrMetallicRoughness": { "roughnessFactor": 0.5 }, "extensions": { "KHR_materials_anisotropy": { "anisotropyStrength": 0.75, "anisotropyRotation": 0.7853982 } } }
            """, "KHR_materials_anisotropy")).surface.anisotropy;

        Expect.Close([0f], [moment[0]], 1e-5f);
        Assert.True(moment[1] < -0.1f);
    }
}
