using System.Numerics;
using System.Numerics.Tensors;
using System.Resources;
using System.Runtime.InteropServices;
using System.Text.Json;
using System.Text.Json.Serialization;
using Rasm.Imaging.Shading;

namespace Rasm.Imaging.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record MaterialChannel(
    material_property Property, string Name, string Exchange, ImmutableArray<string> Inputs, bool Color, bool Derived, int Lanes, parameter_unit Unit, string Code, float Least, float Most,
    string Meaning, ImmutableArray<float> Unformed) {
    internal bool Covers(MaterialChannel other) => other.Property != Property && Property <= other.Property && (int)other.Property + other.Lanes <= (int)Property + Lanes;
}

public sealed record MaterialCase(string Name, uint Value);

public sealed record MaterialParameter(
    string Path, string Meaning, parameter_unit Unit, string Code, material_scalar Scalar, int Lanes, bool Color, ImmutableArray<MaterialCase> Cases) {
    public Option<float> Least { get; init; }
    public Option<float> Most { get; init; }
    public Option<float> UsualLeast { get; init; }
    public Option<float> UsualMost { get; init; }
}

public sealed record MaterialPreset(string Name, ImmutableDictionary<string, ImmutableArray<double>> Values);

public sealed record MaterialMember(string Path, string Part);

public sealed record MaterialStage(
    string Name, ImmutableArray<MaterialParameter> Parameters, ImmutableArray<MaterialMember> Parts, ImmutableArray<MaterialPreset> Presets) {
    public material_role Role { get; init; }
    public int Surfaces { get; init; }
    public float Width { get; init; }
}

public sealed record MaterialListing(ImmutableArray<MaterialStage> Stages, ImmutableArray<MaterialStage> Parts, ImmutableArray<MaterialChannel> Channels) {
    private static readonly JsonSerializerOptions s_json = new(JsonSerializerOptions.Strict) {
        PropertyNamingPolicy = JsonNamingPolicy.SnakeCaseLower,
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

    // --- [PRESETS]

    public Option<MaterialStage> Stage(string name) => (toSeq(Stages) + toSeq(Parts)).Find(stage => string.Equals(stage.Name, name, StringComparison.Ordinal));

    public Fin<TStage> Preset<TStage>(string name) where TStage : unmanaged => Preset(typeof(TStage), name).Map(static record => MemoryMarshal.Read<TStage>(record.AsSpan()));

    public Fin<ImmutableArray<byte>> Preset(Type record, string name)
        => from stage in Stage(record.Name).ToFin(Fault.Of(ImagingReason.Missing, record))
           from preset in toSeq(stage.Presets).Find(held => string.Equals(held.Name, name, StringComparison.Ordinal)).ToFin(Fault.Of(ImagingReason.Missing, (record, name)))
           let scalars = stage.Parameters.ToFrozenDictionary(static parameter => parameter.Path, static parameter => parameter.Scalar, StringComparer.Ordinal)
           from controls in toSeq(preset.Values).Traverse(control => Placed(record, control.Key, scalars[control.Key], control.Value)).As()
           select Filled(MaterialLayout.Size(record), controls);

    private static Fin<(uint Offset, material_scalar Scalar, ImmutableArray<double> Lanes)> Placed(Type record, string path, material_scalar scalar, ImmutableArray<double> lanes)
        => MaterialLayout.Offset(record, path).Map(offset => (offset, scalar, lanes)).ToFin(Fault.Of(ImagingReason.Mismatch, (record, path)));

    private static ImmutableArray<byte> Filled(uint size, Seq<(uint Offset, material_scalar Scalar, ImmutableArray<double> Lanes)> controls) {
        byte[] record = new byte[size];
        foreach ((uint offset, material_scalar scalar, ImmutableArray<double> lanes) in controls) {
            Span<byte> at = record.AsSpan((int)offset);
            _ = scalar switch {
                material_scalar.float32 => Stored<float>(lanes.AsSpan(), at),
                material_scalar.uint32 => Stored<uint>(lanes.AsSpan(), at),
                material_scalar.int32 => Stored<int>(lanes.AsSpan(), at),
                material_scalar.uint16 => Stored<ushort>(lanes.AsSpan(), at),
                material_scalar.uint8 => Stored<byte>(lanes.AsSpan(), at),
            };
        }
        return ImmutableCollectionsMarshal.AsImmutableArray(record);
    }

    private static Unit Stored<TLane>(ReadOnlySpan<double> lanes, Span<byte> at) where TLane : unmanaged, INumberBase<TLane> {
        TensorPrimitives.ConvertTruncating(lanes, MemoryMarshal.Cast<byte, TLane>(at));
        return unit;
    }
}
