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
    string Path, int Offset, string Meaning, parameter_unit Unit, string Code, material_scalar Scalar, int Lanes, bool Color, ImmutableArray<MaterialCase> Cases) {
    public Option<string> Enumeration { get; init; }
    public Option<float> Least { get; init; }
    public Option<float> Most { get; init; }
    public Option<float> UsualLeast { get; init; }
    public Option<float> UsualMost { get; init; }

    public string Named(MaterialCase held) => held.Name[Enumeration.Map(static name => name.Length + 1).IfNone(0)..];

    public Option<MaterialCase> Case(string name) => toSeq(Cases).Find(held => string.Equals(Named(held), name, StringComparison.Ordinal));

    public double[] Read(ReadOnlySpan<byte> record) {
        double[] lanes = new double[Lanes];
        ignore(Scalar switch {
            material_scalar.float32 => Copied<float, double>(record[Offset..], lanes),
            material_scalar.uint32 => Copied<uint, double>(record[Offset..], lanes),
            material_scalar.int32 => Copied<int, double>(record[Offset..], lanes),
            material_scalar.uint16 => Copied<ushort, double>(record[Offset..], lanes),
            material_scalar.uint8 => Copied<byte, double>(record[Offset..], lanes),
        });
        return lanes;

        static Unit Copied<TLane, TValue>(ReadOnlySpan<byte> bytes, Span<TValue> values) where TLane : unmanaged, INumberBase<TLane> where TValue : unmanaged, INumberBase<TValue> {
            TensorPrimitives.ConvertTruncating(MemoryMarshal.Cast<byte, TLane>(bytes)[..values.Length], values);
            return unit;
        }
    }
}

public sealed record MaterialPreset(string Name, ImmutableDictionary<string, ImmutableArray<double>> Values) {
    public Option<string> Source { get; init; }
    public ImmutableDictionary<string, string> Names { get; init; } = ImmutableDictionary<string, string>.Empty;

    public Option<Arr<double>> Lanes(string path) => Values.TryGetValue(path, out ImmutableArray<double> lanes) ? Some(toArray(lanes)) : None;
}

public sealed record MaterialMember(string Path, int Offset, string Part);

public sealed record MaterialStage(
    string Name, int Size, ImmutableArray<MaterialParameter> Parameters, ImmutableArray<MaterialMember> Parts, ImmutableArray<MaterialPreset> Presets) {
    public material_role Role { get; init; }
    public int Surfaces { get; init; }
    public float Width { get; init; }

    public Option<MaterialPreset> Preset(string name) => toSeq(Presets).Find(preset => string.Equals(preset.Name, name, StringComparison.Ordinal));
}

public sealed record MaterialListing(string Digest, JsonElement Interface, ImmutableArray<MaterialStage> Stages, ImmutableArray<MaterialStage> Parts, ImmutableArray<MaterialChannel> Channels) {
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

    internal static TRecord Preset<TRecord>(string name) where TRecord : unmanaged {
        MaterialStage stage = Current.Stage(typeof(TRecord).Name).IfNone(static () => throw new MissingManifestResourceException(typeof(TRecord).Name));
        ImmutableDictionary<string, ImmutableArray<double>> values = stage.Preset(name).IfNone(() => throw new MissingManifestResourceException(name)).Values;
        byte[] record = new byte[stage.Size];
        _ = toSeq(stage.Parameters).Fold(unit, (_, parameter) => values.GetValueOrDefault(parameter.Path, []).AsSpan() switch {
            [] => unit,
            var lanes => parameter.Scalar switch {
                material_scalar.float32 => Stored<float>(lanes, record.AsSpan(parameter.Offset)),
                material_scalar.uint32 => Stored<uint>(lanes, record.AsSpan(parameter.Offset)),
                material_scalar.int32 => Stored<int>(lanes, record.AsSpan(parameter.Offset)),
                material_scalar.uint16 => Stored<ushort>(lanes, record.AsSpan(parameter.Offset)),
                material_scalar.uint8 => Stored<byte>(lanes, record.AsSpan(parameter.Offset)),
            },
        });
        return MemoryMarshal.Read<TRecord>(record);
    }

    private static Unit Stored<TLane>(ReadOnlySpan<double> lanes, Span<byte> at) where TLane : unmanaged, INumberBase<TLane> {
        TensorPrimitives.ConvertTruncating(lanes, MemoryMarshal.Cast<byte, TLane>(at));
        return unit;
    }
}
