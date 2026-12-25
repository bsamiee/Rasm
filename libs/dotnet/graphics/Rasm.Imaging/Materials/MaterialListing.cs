using System.Resources;
using System.Text.Json;
using System.Text.Json.Serialization;
using Rasm.Imaging.Shading;

namespace Rasm.Imaging.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record MaterialChannel(
    material_property Property, string Name, string Exchange, bool Color, int Lanes, parameter_unit Unit, string Code, float Least, float Most, string Meaning,
    ImmutableArray<float> Unformed) {
    public bool IsStored => (int)Property < material_texel.Lanes;

    internal bool Covers(MaterialChannel other) => other != this && Property <= other.Property && (int)other.Property + other.Lanes <= (int)Property + Lanes;
}

public sealed record MaterialCase(string Name, uint Value);

public sealed record MaterialParameter(string Path, string Meaning, parameter_unit Unit, string Code, material_scalar Scalar, int Lanes, ImmutableArray<MaterialCase> Cases) {
    public Option<float> Least { get; init; }
    public Option<float> Most { get; init; }
    public Option<float> UsualLeast { get; init; }
    public Option<float> UsualMost { get; init; }
}

public sealed record MaterialStage(string Name, int Surfaces, ImmutableArray<MaterialParameter> Parameters);

public sealed record MaterialListing(ImmutableArray<MaterialStage> Stages, ImmutableArray<MaterialChannel> Channels) {
    private static readonly JsonSerializerOptions s_json = new(JsonSerializerOptions.Strict) {
        PropertyNamingPolicy = JsonNamingPolicy.SnakeCaseLower,
        UnmappedMemberHandling = JsonUnmappedMemberHandling.Skip,
        Converters = { new JsonStringEnumConverter(), new OptionConverterFactory() },
    };

    public static ReadOnlyMemory<byte> Source { get; } = Embedded();

    public static MaterialListing Current { get; } = JsonSerializer.Deserialize<MaterialListing>(Source.Span, s_json) ?? throw new JsonException(nameof(MaterialListing));

    private static byte[] Embedded() {
        using Stream listing = typeof(MaterialListing).Assembly.GetManifestResourceStream("materials.json") ?? throw new MissingManifestResourceException("materials.json");
        byte[] bytes = new byte[listing.Length];
        listing.ReadExactly(bytes);
        return bytes;
    }
}
