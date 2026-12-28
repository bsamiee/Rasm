using System.Runtime.Intrinsics;
using Rasm.Imaging.Shading;
using Xunit;

namespace Rasm.Materials.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MaterialListingTests {
    [Fact]
    public void APresetFillsEachFieldOfItsRecordAndLeavesTheOthersZero()
        => Assert.Equal(
            new material_texture {
                color = Vector128.Create(0.02f, 0.02f, 0.02f, 1f), roughness = 0.02f, ior = 1f, film = 0.42f, film_ior = 1.33f, specular = Vector128<float>.One, occlusion = 1f,
            },
            MaterialPresets.material_texture_soap_film.Value<material_texture>());

    [Fact]
    public void AListingReadsWithWhatALaterVersionAddsPassedOver() {
        MaterialListing listing = MaterialListing.Read("""
            { "records": [{ "name": "wall", "title": "Wall", "size": 12, "parameters": [
                { "path": "color", "title": "Color", "kind": "color", "offset": 0, "scalar": "float32", "lanes": 3, "unit": 0, "code": "1", "later": 1 }] }], "later": {} }
            """u8);

        Assert.Equal(["color"], listing.Records[0].Parameters.Map(static member => member.Name));
    }
}
